# frozen_string_literal: true

# The numbered options a bridge note carries in its marker, and the exact text that shows them. Execution reads only
# the options; the display is checked to equal what they render, so what runs is what the operator read. The bridge
# implements the same rules and the same renderer, pinned by one shared fixture.
module Umi::Shumabit::SelectionOptions # rubocop:disable Metrics/ModuleLength
  KINDS = %w[reply send-product draft-order-create draft-order-preview payment-qr back-in-stock gift-card-preview contact-save customer-link].freeze
  # Chatwoot checks the outcome of these itself; the others are verified only by the bridge.
  CHATWOOT_VERIFIED = %w[reply send-product draft-order-create contact-save customer-link].freeze
  COMMERCE_KINDS = %w[send-product draft-order-create draft-order-preview payment-qr].freeze
  DRAFT_KINDS = %w[draft-order-create draft-order-preview].freeze
  KEYS = %w[version contact_id tail_message_id dropped items].freeze
  # Only a drafted reply or a note that needs staff carries numbered options.
  OPTION_OUTCOMES = %w[reply needs_staff].freeze
  LABELS = {
    'reply' => 'Send the reply above to the customer.',
    'send-product' => 'Send this product card to the customer:',
    'draft-order-preview' => 'Read prices for this basket and show the create command (no write):',
    'draft-order-create' => 'Create this unpaid Shopify draft; you confirm the customer agreed this basket and market:',
    'payment-qr' => 'Prepare this payment QR privately; you confirm the terms are final:',
    'back-in-stock' => 'Subscribe this email to a restock alert; you confirm the customer asked for it, gave this email, ' \
                       'and no partner store has the item:',
    'gift-card-preview' => 'Preview this gift card order; you confirm every field came from the customer:',
    'contact-save' => 'Save these details to the Chatwoot contact:',
    'customer-link' => 'Link this Chatwoot contact to the Shopify customer:'
  }.freeze
  # Checked case-insensitively, line by line, in the head of the note and in the reply. A line that is a bare selection
  # surrounded only by literal spaces could be read as an approval; prose such as `1. First step` is not.
  RESERVED_LABEL = /Reply to send:|Numbered actions|Proposed actions/i
  BARE_SELECTION_LINE = /\A *[1-6](?:[+,][1-6]){0,5} *\z/
  # Every line boundary either side recognises, so the scan does not depend on a regex engine's multiline rules.
  LINE_BOUNDARY = /\r\n|[\r\u2028\u2029]/
  SHA256 = /\A[a-f0-9]{64}\z/
  DROPPED_PLURAL = 'suggested actions were not valid and are not numbered.'
  JS_TRAILING_SPACE = /#{Umi::ShumabitReply::Evidence::JS_SPACE}\z/

  module_function

  def sha256(text)
    Digest::SHA256.hexdigest(text)
  end

  # JSON with keys sorted at every level and no whitespace, as the bridge pins its marker: keys in UTF-16 code unit
  # order and integral floats as integers, as JavaScript sorts and prints them.
  def canonical_json(value)
    JSON.generate(canonical(value))
  end

  def canonical(value) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    case value
    when Hash
      value.to_h.transform_keys(&:to_s).sort_by { |key, _| key.encode('UTF-16BE').bytes }.to_h.transform_values { |item| canonical(item) }
    when Array then value.map { |item| canonical(item) }
    when Float then value.finite? && value == value.round ? value.to_i : value
    else value
    end
  end

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def valid?(options, marker)
    return false unless OPTION_OUTCOMES.include?(marker['outcome'])
    return false unless options.is_a?(Hash) && options.keys.sort == KEYS.sort && options['version'] == 1
    return false unless id?(options['contact_id']) && id?(options['tail_message_id'])
    return false unless options['dropped'].is_a?(Integer) && options['dropped'].between?(0, 20)

    items = options['items']
    return false unless items.is_a?(Array) && items.length.between?(1, 6) && items.all?(Hash)
    return false unless items.pluck('kind').uniq.length == items.length

    items.each_with_index.all? { |item, index| valid_item?(item, index, marker) }
  end
  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def valid_item?(item, index, marker) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    kind = item['kind']
    if kind == 'reply'
      return false unless index.zero? && marker['outcome'] == 'reply' && item.keys.sort == %w[kind sha256]

      return marker['reply'].is_a?(String) && item['sha256'] == sha256(marker['reply'])
    end
    KINDS.include?(kind) && item.keys.sort == %w[command kind sha256] && item['command'].is_a?(String) &&
      item['sha256'].is_a?(String) && item['sha256'].match?(SHA256) && item['sha256'] == sha256(item['command']) &&
      command_kind(item['command']) == kind
  end

  # The kind each command parses to with its own parser and verb, or nil.
  def command_kind(command)
    return if command.match?(/[\r\u2028\u2029]/)

    case command
    when %r{\A/send-product[ \t]} then send_product_kind(command)
    when %r{\A/draft-order[ \t]} then draft_kind(command)
    when %r{\A/payment-qr (?:draft|order):[1-9]\d*\z} then 'payment-qr'
    when %r{\A/back-in-stock } then back_in_stock_kind(command)
    when %r{\A/gift-card preview\n} then gift_card_kind(command)
    else contact_kind(command)
    end
  end

  def contact_kind(command)
    return 'customer-link' if command.match?(%r{\A/customer-link [1-9]\d*\z})
    return 'contact-save' if command.start_with?("/contact-save\n") && Umi::Shumabit::ContactSave.parse(command)
  end

  def send_product_kind(command)
    Umi::Shopify::ProductSource.parse_command(command) && 'send-product'
  rescue ArgumentError
    nil
  end

  def draft_kind(command)
    parsed = Umi::Shopify::DraftCommand.parse_content!(command)
    if parsed[:type] == 'draft'
      parsed[:preview] ? 'draft-order-preview' : 'draft-order-create'
    end
  rescue ArgumentError
    nil
  end

  def back_in_stock_kind(command)
    tokens = command.split(/ /, -1)
    'back-in-stock' if tokens.length == 3 && tokens.all?(/\A[^\s]+\z/)
  end

  def gift_card_kind(command)
    block = command.split("\n", -1).drop(1)
    'gift-card-preview' if block.any? { |line| line.match?(/\S/) }
  end

  # The numbered block of an option-bearing note. The example approval names the first one or two options.
  def render_options(options)
    items = options['items']
    example = (1..[items.length, 2].min).to_a.join('+')
    lines = ["Numbered actions. To run them, post a private note: #{example}"]
    items.each_with_index do |item, index|
      lines << "#{index + 1}. #{LABELS.fetch(item['kind'])}"
      item['command']&.split("\n", -1)&.each { |line| lines << "    #{line}" }
    end
    dropped = options['dropped']
    lines << (dropped == 1 ? '1 suggested action was not valid and is not numbered.' : "#{dropped} #{DROPPED_PLURAL}") if dropped.positive?
    lines.join("\n")
  end

  # The note must be exactly a head, a blank line and the rendered options, with no reserved label in the head or the
  # reply, so no other text can pose as the numbered block.
  def display_valid?(content, marker) # rubocop:disable Metrics/CyclomaticComplexity
    options = marker['options']
    reply = marker['outcome'] == 'reply' ? "Reply to send:\n#{marker['reply']}\n\n" : ''
    return false if marker['outcome'] == 'reply' && reserved_label?(marker['reply'])

    suffix = "\n\n#{reply}#{render_options(options)}"
    return false unless content.is_a?(String) && content.length > suffix.length && content.end_with?(suffix)

    head = content.delete_suffix(suffix)
    !head.match?(JS_TRAILING_SPACE) && !reserved_label?(head)
  end

  # The displayed text is never changed; only this scan normalises line boundaries.
  def reserved_label?(text)
    return true unless text.is_a?(String)

    text.gsub(LINE_BOUNDARY, "\n").split("\n", -1).any? { |line| line.match?(RESERVED_LABEL) || line.match?(BARE_SELECTION_LINE) }
  end

  def id?(value)
    value.is_a?(Integer) && value.positive? && value <= Umi::ShumabitReply::Evidence::MAX_SAFE_INTEGER
  end
end
