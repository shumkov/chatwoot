# frozen_string_literal: true

class Umi::Funnel::MessageWindow
  META_CHANNELS = %w[Channel::FacebookPage Channel::Instagram].freeze

  def self.policy_for(conversation)
    # Keep the native transport policy authoritative, including the Page-linked Instagram path.
    duration = Conversations::MessageWindowService.new(conversation).send(:messaging_window)
    meta = META_CHANNELS.include?(conversation.inbox.channel_type)
    standard = meta ? Conversations::MessageWindowService::MESSAGING_WINDOW_24_HOURS : duration
    extension = meta && duration != standard ? 'unverified' : 'disabled'
    # Inbox-level transport policy alone is not enough: one Facebook Page inbox carries Messenger and Page-linked
    # Instagram, and the ad-origin entitlement is granted per messaging channel.
    channel = Umi::Funnel::MetaAdOriginWindow.messaging_channel(conversation)
    entitlement = Umi::Funnel::MetaAdOriginWindow.entitlement(conversation)
    { duration: duration, standard: standard, human_extension: extension, messaging_channel: channel, ad_origin_entitlement: entitlement,
      revision: Digest::SHA256.hexdigest([1, conversation.inbox.channel_type, duration&.to_i, extension, channel, entitlement].to_json) }
  end

  # `ad_origin_siblings` is the contact-thread evidence batch-loaded by Umi::Funnel::MetaAdOriginWindow.siblings;
  # when omitted the evaluator loads it only if a verified ad origin needs it.
  def initialize(conversation:, as_of:, messages: nil, policy: nil, historical: false, future_incoming: nil, ad_origin_siblings: nil) # rubocop:disable Metrics/ParameterLists, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    @conversation = conversation
    @as_of = as_of.utc
    @historical = historical
    @policy = policy || self.class.policy_for(conversation)
    raise ArgumentError, 'Window policy belongs to another messaging channel' unless @policy[:messaging_channel] == messaging_channel

    @ad_origin_siblings = ad_origin_siblings
    scope = conversation.messages.where(account_id: conversation.account_id).incoming
    @messages = (messages || scope.where(created_at: ..@as_of).to_a).select do |message|
      message.account_id == conversation.account_id && message.incoming? && message.created_at <= @as_of
    end
    @future_incoming = future_incoming.nil? ? !historical && scope.exists?(['created_at > ?', @as_of]) : future_incoming
  end

  def perform # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
    native = @messages.max_by { |message| [message.created_at, message.id] }
    timed = @messages.filter_map do |message|
      time = trustworthy_time(message)
      [message, time] if time
    end
    trusted, source_at = timed.max_by { |message, time| [time, message.id] }
    ordinary = source_at + @policy[:standard] if source_at && @policy[:standard]
    ad_origin = Umi::Funnel::MetaAdOriginWindow.new(conversation: @conversation, as_of: @as_of, incoming: @messages,
                                                    entitlement: @policy[:ad_origin_entitlement], siblings: @ad_origin_siblings).perform(ordinary)
    deadline = ad_origin[:standard_expires_at]
    # Mirrors the native reply gate, which extends only by a verified ad-origin deadline.
    can_reply = @policy[:duration].nil? ||
                (native.present? && @as_of < [native.created_at + @policy[:duration], ad_origin[:ad_origin_expires_at]].compact.max)
    reason = uncertainty(native, source_at)
    state, reason = window_state(native, deadline, reason)
    { evaluated_at: @as_of.iso8601(6), channel_type: @conversation.inbox.channel_type, messaging_channel: messaging_channel,
      can_reply: can_reply, state: state, reason: reason,
      native_last_incoming_message_id: native&.id, native_last_incoming_at: native&.created_at&.utc&.iso8601(6),
      last_incoming_message_id: trusted&.id, last_incoming_at: source_at&.utc&.iso8601(6),
      standard_expires_at: deadline&.utc&.iso8601(6), human_expires_at: nil, human_extension: @policy[:human_extension],
      standard_window_source: ad_origin[:standard_window_source], ad_origin_extension: ad_origin[:ad_origin_extension],
      ad_origin_message_id: ad_origin[:ad_origin_message_id], ad_origin_at: ad_origin[:ad_origin_at]&.utc&.iso8601(6),
      ad_origin_expires_at: ad_origin[:ad_origin_expires_at]&.utc&.iso8601(6), policy_revision: @policy[:revision],
      basis: @historical ? 'historical_reconstruction_current_policy_history_unavailable' : 'live_persisted_evidence' }
  end

  private

  def trustworthy_time(message)
    return if message.private? || message.content_attributes['deleted']
    return message.created_at unless message.content_attributes['umi_recovered'] == true

    source = Umi::Funnel::EventRecorder.source_time(message.content_attributes['external_created_at'])
    source if source && source <= @as_of
  end

  def uncertainty(native, source_at) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    return 'incompatible_configuration' if @policy[:duration] && @policy[:duration] <= 0
    return 'future_incoming_timestamp' if @future_incoming || future_source_time?
    return unless native
    return 'deleted_incoming' if native.content_attributes['deleted']

    @messages.each do |message|
      next unless message.content_attributes['umi_recovered'] == true

      source = Umi::Funnel::EventRecorder.source_time(message.content_attributes['external_created_at'])
      return 'source_time_unavailable' unless source
    end
    return unless @policy[:duration] && native.created_at != source_at

    # A delayed recovery write explains the mismatch only when it follows the latest trustworthy incoming.
    native_source_at = trustworthy_time(native)
    return if native_source_at && native_source_at < native.created_at && source_at < native.created_at

    'native_incoming_mismatch'
  end

  def future_source_time?
    @messages.any? do |message|
      next false unless message.content_attributes['umi_recovered'] == true

      source = Umi::Funnel::EventRecorder.source_time(message.content_attributes['external_created_at'])
      source && source > @as_of
    end
  end

  def messaging_channel
    Umi::Funnel::MetaAdOriginWindow.messaging_channel(@conversation)
  end

  def window_state(native, deadline, uncertainty)
    return ['unknown', uncertainty] if uncertainty
    return %w[unrestricted no_time_restriction] if @policy[:duration].nil?
    return %w[closed no_incoming] unless native
    return %w[unknown human_extension_unverified] if @as_of >= deadline && @policy[:human_extension] == 'unverified'
    return %w[closed expired] if @as_of >= deadline

    %w[standard_open within_standard_window]
  end
end
