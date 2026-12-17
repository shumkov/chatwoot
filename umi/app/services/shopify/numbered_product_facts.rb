# frozen_string_literal: true

# The only product facts a numbered `/send-product` step may share, derived from Chatwoot's own Shopify read with the
# bridge's online rule. The caller's facts must equal them exactly, with no extra field:
#
# - the product is ACTIVE with a canonical https://umi.store/products/<handle> page;
# - a variant reference needs that variant available for sale with a positive sellableOnlineQuantity, a handle-only
#   reference (single card only) needs one such variant;
# - identity: product_id and title, plus variant_id and variant_title for a variant reference, and the canonical URL
#   with `?variant=<id>` only for a variant reference;
# - a single card's image is the variant image, else the featured image, read at 2048 px; the bridge may send null
#   when its own image check fails, so null is also accepted;
# - catalog items carry identity only, and never a price or an image.
class Umi::Shopify::NumberedProductFacts
  IMAGE = 'url(transform: { maxWidth: 2048, maxHeight: 2048 })'
  PRODUCT = "id handle title status onlineStoreUrl featuredImage { #{IMAGE} }".freeze
  VARIANT_QUERY = <<~GRAPHQL.freeze
    query($id: ID!) { productVariant(id: $id) { id title availableForSale sellableOnlineQuantity image { #{IMAGE} } product { #{PRODUCT} } } }
  GRAPHQL
  HANDLE_QUERY = <<~GRAPHQL.freeze
    query($handle: String!) { productByIdentifier(identifier: { handle: $handle }) { #{PRODUCT} variants(first: 250) { nodes { availableForSale sellableOnlineQuantity } } } }
  GRAPHQL

  def initialize(hook)
    @hook = hook
  end

  # Holds unless the share equals the facts derived for the claimed command.
  def verify!(command, share) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    _, refs = Umi::Shopify::ProductSource.parse_command(command)
    if share[:items]
      held!(:product_mismatch) unless share[:items].length == refs.length
      refs.zip(share[:items]).each { |ref, item| held!(:product_mismatch) unless item.to_hash == derive(ref).except('image_url') }
    else
      expected = derive(refs.sole)
      facts = share[:facts].to_hash
      held!(:product_mismatch) unless facts.key?('image_url') && [nil, expected['image_url']].include?(facts['image_url']) &&
                                      facts.except('image_url') == expected.except('image_url')
    end
  end

  private

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def derive(ref)
    handle, variant_id = reference(ref)
    if variant_id
      variant = query(VARIANT_QUERY, id: "gid://shopify/ProductVariant/#{variant_id}")['productVariant']
      held!(:product_mismatch) unless variant && variant['id'] == "gid://shopify/ProductVariant/#{variant_id}"
      product = variant['product']
    else
      product = query(HANDLE_QUERY, handle: handle)['productByIdentifier']
    end
    held!(:product_mismatch) unless product && product['status'] == 'ACTIVE' && (handle.nil? || handle == product['handle'])
    held!(:not_sellable_online) unless variant ? sellable?(variant) : Array(product.dig('variants', 'nodes')).any? { |node| sellable?(node) }
    held!(:product_mismatch) unless canonical?(product)

    facts = { 'product_id' => product['id'], 'title' => product['title'],
              'image_url' => https(variant&.dig('image', 'url')) || https(product.dig('featuredImage', 'url')),
              'canonical_url' => "https://umi.store/products/#{product['handle']}#{"?variant=#{variant_id}" if variant_id}" }
    variant_id ? facts.merge('variant_id' => variant_id, 'variant_title' => variant['title']) : facts
  end
  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  # A numeric variant id, or a umi.store product URL with an optional `?variant=`.
  def reference(ref)
    return [nil, ref] if ref.match?(Umi::Shopify::ProductSource::NUMERIC_REF)

    uri = URI.parse(ref)
    query = URI.decode_www_form(uri.query.to_s)
    held!(:product_mismatch) unless Umi::Shopify::ProductSource.valid_url?(uri) && Umi::Shopify::ProductSource.valid_query?(query)
    [uri.path.split('/').reject(&:empty?).last, query.to_h['variant']]
  rescue URI::InvalidURIError, ArgumentError
    held!(:product_mismatch)
  end

  def sellable?(variant)
    variant['availableForSale'] == true && variant['sellableOnlineQuantity'].is_a?(Integer) && variant['sellableOnlineQuantity'].positive?
  end

  def canonical?(product)
    uri = URI.parse(product['onlineStoreUrl'].to_s)
    uri.scheme == 'https' && uri.host == 'umi.store' && uri.port == 443 && uri.path == "/products/#{product['handle']}"
  rescue URI::InvalidURIError
    false
  end

  def https(url)
    url if url.is_a?(String) && url.start_with?('https://')
  end

  def query(text, variables)
    response = Umi::Shopify::ClientFactory.graphql_client_for(@hook).query(query: text, variables: variables).body
    held!(:shopify_unavailable) if response['errors'].present?

    response['data'] || {}
  rescue StandardError => e
    raise if e.is_a?(Umi::Shumabit::Selection::Held)

    held!(:shopify_unavailable)
  end

  def held!(reason)
    Umi::Shumabit::Selection.held!(reason)
  end
end
