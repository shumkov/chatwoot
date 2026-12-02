# frozen_string_literal: true

# Captures Meta's ad `referral` object on inbound Facebook/Instagram messages,
# mirroring the shape upstream already accepts for WhatsApp and Twilio.
#
# Meta nests the object inside `message`, not alongside it:
#
#   {"sender" => …, "recipient" => …, "timestamp" => …,
#    "message" => {"mid" => …, "text" => "1. สนใจรับส่วนลด 10%…",
#                  "referral" => {"source" => "ADS", "type" => "OPEN_THREAD",
#                                 "ad_id" => "120252251820030415",
#                                 "ads_context_data" => {"ad_title" => "Video_2", …}}}}
#
# Reading the top-level key instead returns nil, which is indistinguishable
# from an organic conversation — so the nesting is load-bearing, not a detail.
#
# Two layers, answering different questions:
#   * the message keeps the whole object as an immutable record of what arrived
#   * the conversation keeps the three readable fields, so agents and
#     automation rules can see which ad a conversation came from
#
# The conversation write happens AFTER the builder's transaction commits. A
# rescued database error inside that transaction would leave it aborted and the
# customer's message would still die at COMMIT — the failure mode
# `Umi::MessengerAttachmentResilience` documents. Nothing here may cost a
# customer message.
module Umi::FbigAdAttribution
  CONVERSATION_KEYS = %w[meta_ad_id meta_ad_ref meta_ad_title].freeze

  module_function

  def normalize(raw)
    raw.to_h.deep_stringify_keys.presence
  end

  # Meta reuses `message.referral` for Instagram Shops product taps, which carry
  # a `product` object and no ad at all. Only ad referrals get promoted; the raw
  # object is still stored on the message either way.
  def from_ads?(referral)
    referral['source'] == 'ADS'
  end

  # `ref` is set per-ad by whoever builds the campaign and is absent unless they
  # set it — so this degrades to ad_id alone rather than capturing nothing.
  def conversation_pairs(referral)
    {
      'meta_ad_id' => referral['ad_id'],
      'meta_ad_ref' => referral['ref'],
      'meta_ad_title' => referral.dig('ads_context_data', 'ad_title')
    }.transform_values { |value| value.presence&.to_s }.compact
  end

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def valid_source?(message, conversation, referral = message.content_attributes['referral'])
    message.persisted? && message.incoming? && !message.private? && message.created_at.present? &&
      message.account_id == conversation.account_id && message.inbox_id == conversation.inbox_id &&
      message.conversation_id == conversation.id && !message.content_attributes['deleted'] &&
      !message.content_attributes['umi_recovered'] && referral.is_a?(Hash) && from_ads?(referral) &&
      referral['ad_id'].to_s.match?(/\A[1-9]\d*\z/) && message.content_attributes['referral'] == referral
  end

  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def latest_source(conversation)
    conversation.messages.incoming.where(private: false).reorder(created_at: :desc, id: :desc).detect do |message|
      valid_source?(message, conversation)
    end
  end

  def promote(message, referral) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity
    return unless referral.is_a?(Hash) && from_ads?(referral)

    conversation = message.conversation
    contact = conversation.contact
    contact.with_lock do
      next if contact.additional_attributes['umi_profile_redacted']

      conversation.reload.with_lock do
        next unless conversation.contact_id == contact.id

        message.with_lock do
          next unless valid_source?(message, conversation, referral)

          # A delayed older webhook must not replace the latest retained touch.
          latest = latest_source(conversation)
          pairs = conversation_pairs(referral)
          conversation.custom_attributes = conversation.custom_attributes.except(*CONVERSATION_KEYS).merge(pairs) if latest.id == message.id
          conversation.label_list |= ['source-paid-ads'] if Umi::Funnel::Configuration.customer_context_enabled?(conversation.account_id)
          conversation.save!
          log(:referral_promoted, conversation.id, pairs)
        end
      end
    end
  end

  # Erasure counterpart to `promote`. Ad attribution is behavioural data — which
  # ad this person clicked, and when — and the contact_inbox source_id survives
  # erasure because it is how the channel routes messages, so leaving it behind
  # is re-identifying.
  #
  # Message#save! is avoided throughout: it would trip prevent_message_flooding
  # on an active conversation, and would fire MESSAGE_UPDATED webhooks echoing
  # the redaction outward to third parties. `update_all` and `update_columns`
  # both skip validations and callbacks, so either satisfies that.
  #
  # conversations.custom_attributes is `jsonb` and takes `-` directly.
  #
  # messages.content_attributes cannot be touched in SQL at all. It is a `json`
  # column carrying `store … coder: JSON`, so the value is serialized twice and
  # what Postgres holds is a JSON *string*:
  #
  #   content_attributes::text                 "{\"referral\":{…}}"   ← quoted
  #   jsonb_typeof(content_attributes::jsonb)  "string"
  #
  # Every key operator therefore matches nothing — silently. A predicate of
  # `content_attributes::jsonb -> 'referral' IS NOT NULL` returned 0 rows in
  # production against 5029 rows that genuinely carry the key, and the erasure
  # reported success while deleting nothing. Reading through the accessor, which
  # decodes, and writing back through `update_columns`, which re-encodes the
  # same way, is the only form that cannot silently miss.
  def purge_for(contact)
    ActiveRecord::Base.transaction do
      conversation_ids = contact.conversations.pluck(:id)
      next if conversation_ids.empty?

      Conversation.where(id: conversation_ids)
                  .update_all("custom_attributes = custom_attributes - #{CONVERSATION_KEYS.map { |k| "'#{k}'" }.join(' - ')}") # rubocop:disable Rails/SkipsModelValidations
      Conversation.where(id: conversation_ids).find_each do |conversation|
        conversation.label_list -= ['source-paid-ads']
        conversation.send(:save_tags)
        conversation.update_columns(cached_label_list: conversation.label_list.join(', ')) # rubocop:disable Rails/SkipsModelValidations
      end
      purge_message_referrals(conversation_ids)
    end
  end

  def purge_message_referrals(conversation_ids)
    Message.where(conversation_id: conversation_ids).find_each do |message|
      attributes = message.content_attributes
      next if attributes['referral'].blank?

      # rubocop:disable Rails/SkipsModelValidations
      message.update_columns(content_attributes: attributes.except('referral'))
      # rubocop:enable Rails/SkipsModelValidations
    end
  end

  # Meta stamps live webhooks in epoch milliseconds. Some Instagram test payloads use epoch seconds and heal replay
  # passes Graph ISO strings; neither is a webhook clock, so anything but an in-range millisecond integer is dropped.
  def meta_source_timestamp(raw)
    milliseconds = case raw
                   when Integer then raw
                   when String then raw.to_i if raw.match?(/\A\d{13}\z/)
                   end
    return unless milliseconds && Umi::Funnel::MetaAdOriginWindow::SOURCE_MILLISECONDS.cover?(milliseconds)

    Time.at(milliseconds / 1000, milliseconds % 1000, :millisecond).utc.iso8601(3)
  end

  def log(stage, conversation_id, pairs = {})
    Rails.logger.info(
      "[UMI-FBIG] stage=#{stage} conversation=#{conversation_id} " \
      "ad_id=#{pairs['meta_ad_id'] || '-'} ref=#{pairs['meta_ad_ref'] || '-'}"
    )
  rescue StandardError
    nil
  end

  # Reads the referral off the parsed Facebook payload. The parser keeps
  # `@messaging` private and exposes no accessor for it.
  module MessageParser
    def message_referral
      @messaging&.dig('message', 'referral')
    end
  end

  # Shared by both platform builders: store on the message inside the
  # transaction (pure in-memory, cannot poison it), promote to the conversation
  # after it commits.
  module Builder
    def perform
      result = super
      umi_promote_ad_referral
      result
    end

    private

    def umi_promote_ad_referral
      return if @outgoing_echo
      return unless @message&.persisted?

      referral = Umi::FbigAdAttribution.normalize(umi_raw_referral)
      if referral.blank?
        # Log unconditionally. This previously fired only when
        # conversation.previously_new_record? was true, which is never the case
        # by the time promotion runs after the builder transaction commits — so
        # the patch emitted no line at all whether it worked or not, and a real
        # ad conversation arriving with no referral was indistinguishable from
        # the code never running. Observability that cannot observe is worse
        # than none, because its silence reads as evidence.
        #
        # Volume makes the unconditional form safe: this inbox takes on the
        # order of twenty inbound messages per six hours.
        Umi::FbigAdAttribution.log(:referral_absent, @message.conversation_id)
        return
      end

      Umi::FbigAdAttribution.promote(@message, referral)
    rescue StandardError => e
      # Deliberately swallowed: the message is already committed and an
      # attribution failure must never look like a message failure.
      umi_report_attribution_failure(:referral_promote_failed, e)
    end

    def umi_message_params_with_referral(params)
      referral = Umi::FbigAdAttribution.normalize(umi_raw_referral)
      return params if referral.blank? || @outgoing_echo

      params.merge(content_attributes: params[:content_attributes].to_h.merge(referral: referral))
    rescue StandardError => e
      umi_report_attribution_failure(:referral_capture_failed, e)
      params
    end

    # Kept in its own key: external_created_at marks recovered history, and the message-window chronology checks
    # compare it against Rails time, which a live webhook always trails by its transit lag.
    def umi_message_params_with_source_timestamp(params)
      return params if @outgoing_echo || Umi::Fbig::RecoveryContext.source_id.present?

      timestamp = Umi::FbigAdAttribution.meta_source_timestamp(umi_raw_source_timestamp)
      return params unless timestamp

      params.merge(content_attributes: params[:content_attributes].to_h.merge(meta_source_timestamp: timestamp))
    rescue StandardError => e
      umi_report_attribution_failure(:source_timestamp_capture_failed, e)
      params
    end

    def umi_report_attribution_failure(stage, error)
      Rails.logger.warn("[UMI-FBIG] stage=#{stage} error=#{error.class}: #{error.message}")
      ChatwootExceptionTracker.new(error, account: @inbox.account).capture_exception
    rescue StandardError
      # Attribution is enrichment and observability, never part of message
      # persistence. A broken logger or tracker must be equally harmless.
      nil
    end
  end

  module FacebookBuilder
    include Builder

    private

    def umi_raw_referral
      @response.try(:message_referral)
    end

    def umi_raw_source_timestamp
      @response.try(:time_stamp)
    end

    def message_params
      umi_message_params_with_source_timestamp(umi_message_params_with_referral(super))
    end
  end

  # Covers both Instagram builder subclasses — neither overrides `message_params`
  # or `perform`.
  module InstagramBuilder
    include Builder

    private

    def umi_raw_referral
      @messaging.dig(:message, :referral)
    end

    def umi_raw_source_timestamp
      @messaging[:timestamp]
    end

    def message_params
      umi_message_params_with_source_timestamp(umi_message_params_with_referral(super))
    end
  end
end
