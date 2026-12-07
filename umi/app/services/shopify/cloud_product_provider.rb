# frozen_string_literal: true

# Sends a staff product share as a native WhatsApp interactive message:
# - a catalog selection becomes one `product_list` from the inbox's catalog;
# - one exact variant becomes a catalog `product` card when the inbox has a catalog and staff did not ask for a link;
# - anything else, or a catalog card Meta rejects because the item is not in the catalog, becomes a `cta_url` card
#   that opens the attributed umi.store page.
# The returned hash names the format that was sent, so delivery can record it on the row.
module Umi::Shopify::CloudProductProvider
  BODY_LIMIT = 1024
  CATALOG_ITEM_UNAVAILABLE = 131_009

  def send_product_share(phone_number, message)
    card = message.content_attributes.fetch('umi_product_card')
    catalog_id = Umi::Shopify::WhatsappCatalogs.catalog_id_for(message.inbox_id)
    return send_product_list(phone_number, card, catalog_id) if card['items'].is_a?(Array)
    return send_catalog_product(phone_number, message, card, catalog_id) if catalog_id.present? && card['variant_id'].present? &&
                                                                            card['mode'] != 'link'

    product_share_result(post_product_share(phone_number, cta_url_interactive(card)), 'cta_url')
  end

  private

  def send_product_list(phone_number, card, catalog_id)
    return { 'error' => { 'message' => 'WhatsApp catalog is not configured for this inbox.' }, 'format' => 'product_list' } if catalog_id.blank?

    product_items = card['items'].map { |item| { product_retailer_id: item.fetch('variant_id').to_s } }
    interactive = { type: 'product_list', header: { type: 'text', text: 'UMI Selection' },
                    body: { text: interactive_text(card['items'].map { |item| "• #{product_label(item)}" }.join("\n")) },
                    footer: { text: 'UMI' },
                    action: { catalog_id: catalog_id, sections: [{ title: 'Recommended for you', product_items: product_items }] } }
    product_share_result(post_product_share(phone_number, interactive), 'product_list')
  end

  # Meta answers 131009 when the variant is not in the catalog; the customer still gets the product as a website card.
  # Any other failure keeps its own outcome, so an auth, window or rate problem is never hidden behind a second send.
  def send_catalog_product(phone_number, message, card, catalog_id)
    interactive = { type: 'product', body: { text: product_body(card) }, footer: { text: 'UMI' },
                    action: { catalog_id: catalog_id, product_retailer_id: card['variant_id'].to_s } }
    response = post_product_share(phone_number, interactive)
    return product_share_result(response, 'product') unless catalog_item_unavailable?(response)

    Rails.logger.warn("[UMI] WhatsApp catalog item unavailable, sending a website card instead: inbox_id=#{message.inbox_id} " \
                      "catalog_id=#{catalog_id} variant_id=#{card['variant_id']} " \
                      "details=#{response.parsed_response.dig('error', 'error_data', 'details')}")
    fallback = product_share_result(post_product_share(phone_number, cta_url_interactive(card)), 'cta_url_fallback')
    fallback.empty? ? fallback : fallback.merge('fallback_code' => CATALOG_ITEM_UNAVAILABLE)
  end

  def catalog_item_unavailable?(response)
    parsed = response.parsed_response
    !response.success? && response.code.to_i.between?(400, 499) && parsed.is_a?(Hash) && parsed['error'].is_a?(Hash) &&
      parsed.dig('messages', 0, 'id').blank? && parsed.dig('error', 'code').to_i == CATALOG_ITEM_UNAVAILABLE
  end

  def cta_url_interactive(card)
    header = { type: 'image', image: { link: card['image_url'] } } if card['image_url'].present?
    { type: 'cta_url', header: header, body: { text: product_body(card) }, footer: { text: 'umi.store' },
      action: { name: 'cta_url', parameters: { display_text: 'View product', url: card.fetch('url') } } }.compact
  end

  def post_product_share(phone_number, interactive)
    body = { messaging_product: 'whatsapp', recipient_type: 'individual', to: phone_number, type: 'interactive', interactive: interactive }
    HTTParty.post("#{phone_id_path('v24.0')}/messages", headers: api_headers, body: with_messaging_account_id(body).to_json, timeout: 30)
  end

  # The card itself carries the link or cart button, so the text never repeats the attributed URL.
  def product_body(card)
    price = card['price']&.then { |p| "#{p.fetch('amount')} #{p.fetch('currency')} (#{p.fetch('market')})" }
    interactive_text([product_label(card), price].compact.join(' · '))
  end

  def product_label(item)
    variant = item['variant_title'] unless item['variant_title'] == 'Default Title'
    [item.fetch('title'), variant.presence].compact.join(' · ')
  end

  def interactive_text(text)
    text.truncate(BODY_LIMIT, omission: '…')
  end

  # An accepted send has a message ID; a Meta error is a definite rejection; anything else is unknown and returns {}.
  def product_share_result(response, format)
    parsed = response.parsed_response
    return {} unless parsed.is_a?(Hash)

    message_id = parsed.dig('messages', 0, 'id')
    return { 'message_id' => message_id, 'format' => format } if response.success? && message_id.present? && parsed['error'].blank?
    return { 'error' => parsed['error'], 'format' => format } if parsed['error'].present?

    {}
  end
end
