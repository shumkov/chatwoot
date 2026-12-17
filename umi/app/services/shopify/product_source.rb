# frozen_string_literal: true

# A staff note names one product (`/send-product <ref>`), one product as a website card (`/send-product link <ref>`) or a
# catalog selection of 2 to 30 exact variants (`/send-product <ref1> <ref2> ...`). The share must be exactly what the note
# asks for, in both directions: a single-product note never verifies a list, and a link note never verifies a catalog card.
class Umi::Shopify::ProductSource
  MAX_ITEMS = 30
  NUMERIC_REF = /\A[1-9]\d*\z/

  # A numbered step passes the command its approval claimed; a typed command is the source note itself.
  def self.verify!(source, payload, content: source.content)
    raise ArgumentError, 'Staff command is unavailable' unless staff_source?(source)

    mode, refs = parse_command(content.to_s)
    if refs.one?
      verify_single!(refs.sole, mode, payload)
    else
      verify_items!(refs, payload)
    end
    source.sender_id
  end

  def self.parse_command(content)
    command = content.match(%r{\A/send-product((?:[ \t]+[^\s\u2028\u2029]+)+)[ \t]*\z})
    raise ArgumentError, 'Invalid product command' unless command

    refs = command[1].split
    mode = refs.shift if refs.first == 'link'
    raise ArgumentError, 'Invalid product command' if mode && !refs.one?
    raise ArgumentError, "A catalog selection holds at most #{MAX_ITEMS} products" if refs.length > MAX_ITEMS

    [mode, refs]
  end

  def self.verify_single!(ref, mode, payload)
    raise ArgumentError, 'Product does not match command' if payload.key?('items') || payload['mode'].presence != mode
    raise ArgumentError, 'Product does not match command' unless ref_matches?(ref, payload)
  end

  def self.verify_items!(refs, payload)
    variant_ids = refs.map { |ref| ref_variant_id(ref) }
    raise ArgumentError, 'Every product in a catalog selection needs an exact variant' if variant_ids.any?(&:nil?)
    raise ArgumentError, 'A catalog selection cannot repeat a variant' unless variant_ids.uniq.length == variant_ids.length
    raise ArgumentError, 'Products do not match command' unless items_match?(refs, payload)
  end

  def self.items_match?(refs, payload)
    items = payload['items']
    items.is_a?(Array) && items.length == refs.length && payload['mode'].blank? && payload['url'].blank? &&
      refs.zip(items).all? { |ref, item| item.is_a?(Hash) && ref_matches?(ref, item) }
  end

  def self.ref_matches?(ref, facts)
    ref.match?(NUMERIC_REF) ? facts['variant_id'].to_s == ref : url_matches?(ref, facts)
  end

  def self.ref_variant_id(ref)
    return ref if ref.match?(NUMERIC_REF)

    uri = URI.parse(ref)
    query = URI.decode_www_form(uri.query.to_s)
    query.to_h['variant'] if valid_url?(uri) && valid_query?(query)
  rescue URI::InvalidURIError, ArgumentError
    nil
  end

  # Any token caller can create an outgoing row with card attributes that point at a real staff note; only the row the
  # shares endpoint recorded on that note is the card staff asked for.
  def self.bound_share!(source, message)
    return if source.content_attributes['umi_product_share_message_id'] == message.id

    raise ArgumentError, 'Product card is not the share its staff note created.'
  end

  # The automation writes as the same user as staff, with an access token, so only a note that Chatwoot marked as
  # written from a signed-in session of its sender is a staff command.
  def self.staff_source?(source)
    source.private? && source.outgoing? && source.sender.is_a?(User) &&
      source.content_attributes[Umi::SignedInNoteProvenance::KEY] == source.sender_id &&
      source.account.account_users.exists?(user_id: source.sender_id) &&
      !source.content_attributes['shumabit_bridge'] && !source.content_attributes['deleted']
  end

  def self.url_matches?(ref, facts)
    uri = URI.parse(ref)
    query = URI.decode_www_form(uri.query.to_s)
    canonical = URI.parse(facts['canonical_url'] || facts['url'].to_s)
    valid_url?(uri) && valid_query?(query) &&
      uri.path.split('/').reject(&:empty?).last == canonical.path.split('/').last &&
      facts['variant_id'].to_s == query.to_h['variant'].to_s
  rescue URI::InvalidURIError
    false
  end

  def self.valid_query?(query)
    query.length <= 1 && query.all? { |key, value| key == 'variant' && value.match?(/\A[1-9]\d*\z/) }
  end

  def self.valid_url?(uri)
    uri.scheme == 'https' && uri.host == 'umi.store' && uri.port == 443 && uri.userinfo.nil? && uri.fragment.nil? &&
      uri.path.match?(%r{\A/(?:th/)?products/[a-z0-9-]+/?\z})
  end
end
