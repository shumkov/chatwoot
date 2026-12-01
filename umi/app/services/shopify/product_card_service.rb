# frozen_string_literal: true

# The authenticated command endpoint verifies the staff source before calling this service.
class Umi::Shopify::ProductCardService
  FIELDS = %w[product_id title variant_id variant_title image_url canonical_url snapshot_at price].freeze

  def initialize(conversation:, facts:, source_id:, requested_by:, sender: nil)
    @conversation = conversation
    @facts = facts.stringify_keys.slice(*FIELDS)
    @source_id = source_id
    @requested_by = requested_by
    @sender = sender
  end

  def perform
    uri = canonical_uri
    token = Umi::Shopify::OrderLinkTokenService.mint(account_id: @conversation.account_id,
                                                     conversation_id: @conversation.id, contact_id: @conversation.contact_id)
    verify_claim!(token)
    uri.query = URI.encode_www_form(URI.decode_www_form(uri.query.to_s).to_h.except('umi_cw').to_a + [['umi_cw', token]])
    card = @facts.except('canonical_url').merge('version' => 1, 'url' => uri.to_s, 'source_id' => @source_id, 'requested_by' => @requested_by)
    create_message(card)
  rescue StandardError
    Umi::Shopify::OrderLinkTokenService.discard(token) if token
    raise
  end

  private

  def create_message(card)
    @conversation.messages.create!(account_id: @conversation.account_id, inbox_id: @conversation.inbox_id,
                                   sender: @sender, message_type: :outgoing, content_type: :text, private: false,
                                   content: summary(card['url']), content_attributes: { 'umi_product_card' => card })
  end

  def canonical_uri
    uri = URI.parse(@facts.fetch('canonical_url'))
    raise ArgumentError, 'Expected canonical UMI product URL' unless uri.scheme == 'https' && uri.host == 'umi.store' &&
                                                                     uri.path.match?(%r{\A/products/[a-z0-9-]+\z}) && uri.userinfo.nil?

    uri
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
