# frozen_string_literal: true

# Resolves WhatsApp catalog retailer IDs (the numeric Shopify variant IDs) to product names, variants and prices for a
# readable incoming cart or product enquiry.
#
# It runs inside the incoming-webhook transaction, so it must be quick and must never raise: one batched Admin GraphQL
# request with short timeouts, called directly rather than through ClientFactory (whose Context.setup takes a process-wide
# lock and whose client waits up to a minute). The hook is read before the request, outside the rescue, so a database
# error is never swallowed inside the open transaction. Any Shopify failure returns {} and the message shows raw IDs.
class Umi::Shopify::VariantLookup
  SHOP_HOST = /\A[a-z0-9-]+\.myshopify\.com\z/
  RETAILER_ID = /\A[1-9]\d{0,19}\z/
  MAX_IDS = 50
  VARIANT_GID = 'gid://shopify/ProductVariant/'
  QUERY = <<~GRAPHQL
    query($ids: [ID!]!) {
      shop { currencyCode }
      nodes(ids: $ids) {
        ... on ProductVariant {
          id
          title
          price
          product { id title handle onlineStoreUrl }
        }
      }
    }
  GRAPHQL

  # Returns { variant_id => { 'product_id', 'title', 'variant_title', 'price', 'currency', 'url' } } for the IDs Shopify
  # knows; unknown, malformed or unresolved IDs are simply absent.
  def self.call(account_id, retailer_ids)
    ids = Array(retailer_ids).map(&:to_s).grep(RETAILER_ID).uniq.first(MAX_IDS)
    return {} if ids.empty?

    hook = Integrations::Hook.enabled.find_by(account_id: account_id, app_id: 'shopify')
    return {} unless hook && hook.access_token.present? && hook.reference_id.to_s.match?(SHOP_HOST)

    fetch(hook.reference_id, hook.access_token, ids.map { |id| "#{VARIANT_GID}#{id}" })
  end

  def self.fetch(shop, access_token, gids)
    response = HTTParty.post("https://#{shop}/admin/api/#{Umi::Shopify::ClientFactory::API_VERSION}/graphql.json",
                             headers: { 'X-Shopify-Access-Token' => access_token, 'Content-Type' => 'application/json' },
                             body: { query: QUERY, variables: { ids: gids } }.to_json, open_timeout: 2, read_timeout: 3)
    body = response.parsed_response
    unless response.success? && body.is_a?(Hash) && body['errors'].blank? && body['data'].is_a?(Hash)
      Rails.logger.warn("[UMI] Shopify variant lookup failed: HTTP #{response.code}")
      return {}
    end

    variants(body['data'], gids)
  rescue StandardError => e
    Rails.logger.warn("[UMI] Shopify variant lookup failed: #{e.class}")
    {}
  end

  def self.variants(data, gids)
    currency = data['shop'].try(:[], 'currencyCode')
    data['nodes'].to_a.filter_map { |node| variant(node, currency) if node.is_a?(Hash) && gids.include?(node['id']) }.to_h
  end

  # Only a umi.store page is kept as the product link, so a message never carries some other host Shopify returned.
  def self.variant(node, currency)
    product = node['product']
    return unless product.is_a?(Hash) && product['title'].present?

    url = product['onlineStoreUrl'] if product['onlineStoreUrl'].to_s.start_with?('https://umi.store/')
    [node['id'].delete_prefix(VARIANT_GID), { 'product_id' => product['id'], 'title' => product['title'], 'variant_title' => node['title'],
                                              'price' => node['price'], 'currency' => currency, 'url' => url }]
  end
  private_class_method :fetch, :variants, :variant
end
