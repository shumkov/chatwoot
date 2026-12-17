# frozen_string_literal: true

# The authenticated command endpoint verifies the staff source before calling this service.
class Umi::Shopify::ProductCardService
  FIELDS = %w[product_id title variant_id variant_title image_url canonical_url snapshot_at price].freeze
  ITEM_FIELDS = %w[product_id title variant_id variant_title canonical_url snapshot_at].freeze
  MAX_ITEMS = Umi::Shopify::ProductSource::MAX_ITEMS
  NUMERIC_ID = Umi::Shopify::ProductSource::NUMERIC_REF

  # A share is either one product (`facts`, optionally as a website card with `mode: 'link'`) or a catalog selection of
  # 2 to 30 exact variants (`items`). A numbered share also records the approval step that created it (`selection`), so
  # delivery and retry can prove the card's provenance.
  def initialize(conversation:, source_id:, requested_by:, facts: nil, items: nil, mode: nil, sender: nil, selection: nil) # rubocop:disable Metrics/ParameterLists
    raise ArgumentError, 'Send either product facts or catalog items' unless facts.nil? ^ items.nil?
    raise ArgumentError, 'Unknown product share mode' unless mode.nil? || (mode == 'link' && items.nil?)

    @conversation = conversation
    @facts = facts.to_h.stringify_keys.slice(*FIELDS)
    @items = items&.map { |item| item.to_h.stringify_keys.slice(*ITEM_FIELDS) }
    @mode = mode
    @source_id = source_id
    @requested_by = requested_by
    @sender = sender
    @selection = selection
  end

  def perform
    return create_message(catalog_card, catalog_summary) if @items

    uri = canonical_uri(@facts.fetch('canonical_url'))
    token = Umi::Shopify::OrderLinkTokenService.mint(account_id: @conversation.account_id,
                                                     conversation_id: @conversation.id, contact_id: @conversation.contact_id)
    verify_claim!(token)
    card = product_card(attributed_url(uri, token))
    create_message(card, summary(card['url']))
  rescue StandardError
    Umi::Shopify::OrderLinkTokenService.discard(token) if token
    raise
  end

  private

  def create_message(card, content)
    @conversation.messages.create!(account_id: @conversation.account_id, inbox_id: @conversation.inbox_id,
                                   sender: @sender, message_type: :outgoing, content_type: :text, private: false,
                                   content: content, content_attributes: { 'umi_product_card' => card })
  end

  def attributed_url(uri, token)
    uri.query = URI.encode_www_form(URI.decode_www_form(uri.query.to_s).to_h.except('umi_cw').to_a + [['umi_cw', token]])
    uri.to_s
  end

  def product_card(url)
    card = @facts.except('canonical_url').merge('version' => 1, 'url' => url, 'source_id' => @source_id, 'requested_by' => @requested_by)
    card = card.merge('mode' => @mode) if @mode
    with_selection(card)
  end

  def with_selection(card)
    @selection ? card.merge('selection' => @selection) : card
  end

  def canonical_uri(url)
    uri = URI.parse(url)
    raise ArgumentError, 'Expected canonical UMI product URL' unless uri.scheme == 'https' && uri.host == 'umi.store' &&
                                                                     uri.path.match?(%r{\A/products/[a-z0-9-]+\z}) && uri.userinfo.nil?

    uri
  rescue URI::InvalidURIError
    raise ArgumentError, 'Expected canonical UMI product URL'
  end

  # A catalog selection carries no attributed link: the customer adds items to a WhatsApp cart instead of opening a page.
  # Each item keeps its canonical URL so delivery and retry can match it against the staff note again.
  def catalog_card
    raise ArgumentError, 'A catalog selection needs 2 to 30 products' unless @items.length.between?(2, MAX_ITEMS)

    @items.each do |item|
      item['variant_id'] = item['variant_id'].to_s
      raise ArgumentError, 'Every catalog product needs an exact variant' unless item['variant_id'].match?(NUMERIC_ID)
      raise ArgumentError, 'Every catalog product needs a title' if item['title'].blank?

      canonical_uri(item['canonical_url'].to_s)
    end
    raise ArgumentError, 'A catalog selection cannot repeat a variant' unless @items.uniq { |item| item['variant_id'] }.length == @items.length

    with_selection({ 'version' => 1, 'items' => @items, 'source_id' => @source_id, 'requested_by' => @requested_by })
  end

  def catalog_summary
    lines = @items.map do |item|
      variant = item['variant_title'] unless item['variant_title'] == 'Default Title'
      "• #{[item['title'], variant.presence].compact.join(' — ')}"
    end
    "Catalog selection (#{@items.length} items):\n#{lines.join("\n")}"
  end

  def verify_claim!(token)
    claim = Umi::Shopify::OrderLinkTokenService.peek(token)
    raise ArgumentError, 'Attribution claim mismatch' unless claim.values_at('account_id', 'conversation_id', 'contact_id') ==
                                                             [@conversation.account_id, @conversation.id, @conversation.contact_id]
  end

  # On WhatsApp the summary is the caption the customer receives. Elsewhere staff read it on the row while the customer
  # sees the card, so it states only what the card shows.
  def summary(url)
    price = @facts['price']
    price = "#{price.fetch('amount')} #{price.fetch('currency')} (#{price.fetch('market')})" if price
    return [@facts.fetch('title'), @facts['variant_title'], price, url].compact.join("\n") if @conversation.inbox.channel.is_a?(Channel::Whatsapp)

    card = ["Card: #{@facts.fetch('title')}", @facts['variant_title'], price].compact.join(' · ')
    price ? "#{card}. View product." : "#{card} · View product. No price shown."
  end
end
