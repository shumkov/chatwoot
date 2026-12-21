# frozen_string_literal: true

class Umi::Funnel::CollaborationOffer
  ATTRIBUTE = 'umi_collaboration_offer'
  QUEUE_STATUSES = %w[open pending snoozed].freeze
  SAFE_TEXT = %r{\A[A-Za-z0-9 .,!?'&()+:/-]+\z}
  LINK = %r{//|\b(?:https?|ftp|mailto|tel|javascript|data):|\b[a-z0-9-]+\.[a-z]{2,}\b}i
  PHONE = %r{(?:\d[\s().+/-]*){6}\d}
  CURRENCY = /
    (?<![a-z])(?:thb|baht|bath|bht|usd|dollars?|bucks?|eur|euros?|gbp|pounds?|yen|cny|rmb|yuan|jpy|aud|sgd|cad|rub|rubles?|rupees?)(?![a-z])
  /ix
  PRICE = /\b(?:price|fee|rate|budget|cost|charge)(?: of| is)?[: ]+\d|\b\d[\d.,]* (?:each|per (?:post|video|shoot|hour))\b|\bfor \d[\d.,]*[.!?,)]?\z/i
  AMOUNT = /\d{3,}|\d[.,]\d{3}|\d\s?[kmb]\b/i

  def self.screen(decision)
    topics = decision.fetch('topics').pluck('label')
    return unless decision['status'] == 'not_sales' && topics.include?('collaboration_request') && !mixed_topics?(topics)

    offer = decision.fetch('collaboration_offer').unicode_normalize(:nfkc).tr('’‘“”–—', %q(''""--)).squish
    return unless offer.match?(SAFE_TEXT)
    return if [LINK, PHONE, CURRENCY, PRICE, AMOUNT].any? { |pattern| offer.match?(pattern) }

    offer[0, 120].rstrip
  end

  def self.mixed_topics?(topics)
    topics.any? { |label| label.start_with?('intent-', 'support-') }
  end

  # The caller holds the conversation lock. Skip callbacks so a backfill
  # cannot dispatch a conversation update or generate a message.
  def self.fill!(conversation, screened_offer)
    return if screened_offer.blank? || conversation.custom_attributes[ATTRIBUTE].present?

    conversation.update_columns(custom_attributes: conversation.custom_attributes.merge(ATTRIBUTE => screened_offer)) # rubocop:disable Rails/SkipsModelValidations
  end

  def self.clear!(conversation)
    attributes = conversation.custom_attributes
    conversation.update!(custom_attributes: attributes.except(ATTRIBUTE)) if attributes.key?(ATTRIBUTE)
  end

  def self.backfill(label:, write:)
    raise ArgumentError, 'Expected a single queue label' unless label.is_a?(String) && label.match?(/\A[a-z0-9][a-z0-9_-]*\z/)
    raise ArgumentError, 'Write must be a boolean' unless [true, false].include?(write)

    Conversation.where(account_id: Umi::Funnel::Configuration.account_ids, inbox_id: Umi::Funnel::ConversationClassifier.inbox_ids,
                       status: QUEUE_STATUSES).tagged_with([label]).find_each.with_object({}) do |conversation, summaries|
      entry = backfill_entry(conversation, label, write: write)
      summaries[conversation.id] = entry if entry
    end
  end

  def self.backfill_entry(conversation, label, write:)
    new(conversation, label).summarize(write: write)
  rescue Umi::Funnel::ClassificationClient::InvalidDecision, Timeout::Error, Errno::ETIMEDOUT, Faraday::TimeoutError,
         Faraday::ConnectionFailed, RubyLLM::Error => e
    case e
    when Faraday::ConnectionFailed
      raise unless e.wrapped_exception.is_a?(Timeout::Error)
    when RubyLLM::Error
      raise unless [408, 504].include?(e.response&.status)
    end
    { error: e.class.name }
  end
  private_class_method :backfill_entry

  def initialize(conversation, label)
    @conversation = conversation
    @label = label
    @contact = conversation.contact
  end

  def summarize(write:)
    return unless eligible?

    input = offer_input
    return unless input

    comparison = @context.comparison(input)
    decision = Umi::Funnel::ClassificationClient.new.classify(input)
    decision = Umi::Funnel::ClassificationClient.validate!(decision, input)
    offer = decision.fetch('collaboration_offer').presence
    return unless offer

    topic = decision.fetch('topics').find { |entry| entry['label'] == 'collaboration_request' }
    return unless Umi::Funnel::TopicCorrection.permitted?(topic, input)

    confirm_offer(offer, comparison, write: write)
  rescue ActiveRecord::RecordNotFound
    nil
  end

  private

  def public_messages
    Umi::Funnel::ClassificationContext.public_messages(@conversation)
  end

  def offer_input
    as_of = Time.current
    @cutoff = public_messages.maximum(:id)
    return unless @cutoff

    @context = Umi::Funnel::ClassificationContext.new(@conversation, watermark: public_messages.incoming.maximum(:id), cutoff: @cutoff,
                                                                     boundary: Umi::Funnel::Configuration.started_at, as_of: as_of)
    input = @context.build
    return if input.fetch(:incoming_ids).empty? || @contact.reload.additional_attributes['umi_profile_redacted']
    return if Umi::Funnel::ClassificationClient.uncertainty(input)

    input
  end

  def eligible?
    return false if @contact.additional_attributes['umi_profile_redacted']
    return false unless @conversation.contact_id == @contact.id && QUEUE_STATUSES.include?(@conversation.status)

    status = @conversation.custom_attributes['umi_sales_status']
    [nil, 'unevaluated', 'not_sales'].include?(status) && @conversation.label_list.include?(@label) &&
      !self.class.mixed_topics?(@conversation.label_list) && @conversation.custom_attributes[ATTRIBUTE].blank?
  end

  def confirm_offer(offer, comparison, write:)
    @contact.with_lock do
      @conversation.reload.with_lock do
        next unless eligible? && configured_scope?

        @conversation.messages.where(id: comparison.fetch(:input).fetch(:messages).pluck(:id)).reorder(:id).lock.load
        next if public_messages.maximum(:id) != @cutoff || @context.comparison(@context.build) != comparison
        next if write && !self.class.fill!(@conversation, offer)

        offer
      end
    end
  end

  def configured_scope?
    Umi::Funnel::Configuration.enabled?(@conversation.account_id) && Umi::Funnel::ConversationClassifier.inbox_ids.include?(@conversation.inbox_id)
  end
end
