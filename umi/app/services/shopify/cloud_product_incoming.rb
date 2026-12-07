# frozen_string_literal: true

# Makes WhatsApp catalog carts and product enquiries readable for staff. Retailer IDs are Shopify variant IDs, so each
# item is named from Shopify when it resolves; otherwise its raw ID stays visible. Nothing here creates a Shopify order.
module Umi::Shopify::CloudProductIncoming
  MAX_ORDER_ITEMS = 50

  private

  def create_regular_message(message)
    return super if outgoing_echo

    return create_catalog_order(message) if message_type == 'order'

    super
    annotate_product_enquiry(message)
  end

  def create_catalog_order(message)
    order = message[:order].is_a?(Hash) ? message[:order].with_indifferent_access : {}.with_indifferent_access
    products = Array(order[:product_items])
    items = catalog_items(products.first(MAX_ORDER_ITEMS))
    create_message(message, source_id: message[:id])
    @message.content = catalog_order_content(order, items, products.length - items.length)
    @message.content_attributes = @message.content_attributes.merge('umi_whatsapp_catalog' =>
      { 'kind' => 'order', 'catalog_id' => order[:catalog_id].to_s, 'items' => items, 'mapped' => items.any? { |item| item['title'] } })
    @message.save!
  end

  def catalog_items(products)
    items = products.map do |item|
      item = item.is_a?(Hash) ? item.with_indifferent_access : {}
      { 'retailer_id' => item[:product_retailer_id].to_s, 'quantity' => item[:quantity].to_s,
        'item_price' => item[:item_price]&.to_s, 'currency' => item[:currency]&.to_s }.compact
    end
    variants = Umi::Shopify::VariantLookup.call(inbox.account_id, items.pluck('retailer_id'))
    items.map { |item| item.merge(variants.fetch(item['retailer_id'], {}).slice('title', 'variant_title', 'url')) }
  end

  def catalog_order_content(order, items, hidden)
    lines = ['WhatsApp catalog order received. No Shopify order or payment was created.',
             "Catalog: #{order[:catalog_id].presence || 'unknown'}"]
    lines += items.map { |item| catalog_item_line(item) }
    lines << 'Item details unavailable.' if items.empty?
    lines << "#{hidden} more items not shown." if hidden.positive?
    lines << catalog_total(items) if hidden.zero?
    lines << order[:text].to_s if order[:text].present?
    lines.compact.join("\n")
  end

  def catalog_item_line(item)
    quantity = catalog_quantity(item) || item['quantity'].presence || 'unknown'
    price = catalog_price(item)
    price = " · #{format_amount(price)} #{item['currency']}".rstrip if price
    return "• Product #{item['retailer_id'].presence || 'unknown'} × #{quantity}#{price}" unless item['title']

    "• #{item['title']}#{variant_suffix(item['variant_title'])} × #{quantity}#{price} (variant #{item['retailer_id']})"
  end

  # A total is shown only when every item has a usable price and quantity in one currency, so it is never partial.
  def catalog_total(items)
    currencies = items.pluck('currency').uniq
    amounts = items.map { |item| [catalog_price(item), catalog_quantity(item)] }
    return if currencies.length != 1 || currencies.first.blank? || amounts.flatten.any?(&:nil?)

    "Total: #{format_amount(amounts.sum { |price, quantity| price * quantity })} #{currencies.first}"
  end

  def catalog_quantity(item)
    item['quantity'].to_i if item['quantity'].to_s.match?(/\A[1-9]\d{0,5}\z/)
  end

  def catalog_price(item)
    price = BigDecimal(item['item_price'].to_s, exception: false)
    price if price&.finite? && !price.negative?
  end

  def format_amount(amount)
    ActiveSupport::NumberHelper.number_to_rounded(amount, precision: 2)
  end

  def variant_suffix(variant_title)
    variant_title.present? && variant_title != 'Default Title' ? " — #{variant_title}" : ''
  end

  def annotate_product_enquiry(message)
    context = message[:context]
    referred = context[:referred_product] if context.is_a?(Hash)
    return unless referred.is_a?(Hash)

    catalog_id = referred[:catalog_id].to_s
    retailer_id = referred[:product_retailer_id].to_s
    variant = Umi::Shopify::VariantLookup.call(inbox.account_id, [retailer_id])[retailer_id]
    @message.content = [@message.content, product_enquiry_detail(catalog_id, retailer_id, variant)].compact.join("\n")
    attributes = { 'kind' => 'enquiry', 'catalog_id' => catalog_id, 'retailer_id' => retailer_id, 'mapped' => variant.present? }
    attributes.merge!(variant.slice('title', 'variant_title', 'url')) if variant
    @message.content_attributes = @message.content_attributes.merge('umi_whatsapp_catalog' => attributes)
    @message.save!
  end

  def product_enquiry_detail(catalog_id, retailer_id, variant)
    return "Product enquiry: catalog #{catalog_id.presence || 'unknown'}, product #{retailer_id.presence || 'unknown'}." unless variant

    price = BigDecimal(variant['price'].to_s, exception: false)
    price = " · #{format_amount(price)} #{variant['currency']}".rstrip if price&.finite?
    "[Catalog item: #{variant['title']}#{variant_suffix(variant['variant_title'])}#{price} (variant #{retailer_id})]"
  end
end
