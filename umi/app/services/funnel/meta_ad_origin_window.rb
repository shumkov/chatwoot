# frozen_string_literal: true

# Meta keeps the standard messaging window open for up to seven days from a person's first message after a
# Click-to-Messenger or Click-to-Direct ad tap. Meta exposes no eligibility field, so the extension is granted only
# on persisted proof:
#
# * the ADS/OPEN_THREAD referral sits on the earliest incoming of the whole contact thread (every conversation sharing
#   the account, inbox and contact_inbox), on a clean live webhook message;
# * Meta's own webhook clock for that message was captured live (`meta_source_timestamp`) and no other incoming in
#   the thread carries an earlier Meta clock;
# * the messaging channel was separately verified and named in UMI_META_AD_ORIGIN_7D_VERIFIED_CHANNELS, and its
#   HUMAN_AGENT flag is off, because senders stamp MESSAGE_TAG HUMAN_AGENT whenever it is on and that tag forbids
#   promotional content.
#
# Anything less keeps the ordinary 24-hour window and reports the ad origin as `unverified` until a seven-day window
# could no longer be open anyway.
class Umi::Funnel::MetaAdOriginWindow
  CHANNELS_ENV = 'UMI_META_AD_ORIGIN_7D_VERIFIED_CHANNELS'
  MESSAGING_CHANNELS = %w[messenger instagram].freeze
  META_CHANNEL_TYPES = %w[Channel::FacebookPage Channel::Instagram].freeze
  EXTENSION = 7.days
  # The ingestion path writes Time#iso8601(3) in UTC; this fixed width also keeps SQL text comparison chronological.
  SOURCE_TIMESTAMP_FORMAT = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z\z/
  # Meta webhooks stamp epoch milliseconds; anything outside 2020..2100 is a unit or payload error, never a clock.
  SOURCE_MILLISECONDS = (1_577_836_800_000..4_102_444_800_000)
  SOURCE_TIMESTAMP_SQL_FORMAT = '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[.][0-9]{3}Z$'
  # Message's store coder wraps its JSON as a string, so key operators need the decoded value.
  CONTENT_ATTRIBUTES_SQL = "CASE WHEN json_typeof(messages.content_attributes) = 'string' " \
                           "THEN (messages.content_attributes #>> '{}')::json ELSE messages.content_attributes END"
  Sibling = Struct.new(:first_at, :first_id, :earliest_source_at)

  def self.verified_channels
    raw = ENV.fetch(CHANNELS_ENV, '')
    return [] if raw.strip.empty?

    tokens = raw.split(',', -1).map(&:strip)
    return tokens.uniq if (tokens - MESSAGING_CHANNELS).empty?

    raise ArgumentError, "#{CHANNELS_ENV} accepts only #{MESSAGING_CHANNELS.join(', ')}, got #{raw.inspect}"
  end

  def self.messaging_channel(conversation)
    type = conversation.inbox.channel_type
    return 'instagram' if type == 'Channel::Instagram' || conversation.additional_attributes['type'] == 'instagram_direct_message'

    type == 'Channel::FacebookPage' ? 'messenger' : 'other'
  end

  # Page-linked Instagram sends through the Messenger path, which reads the Messenger HUMAN_AGENT flag.
  def self.entitlement(conversation)
    channel = messaging_channel(conversation)
    return 'not_applicable' unless MESSAGING_CHANNELS.include?(channel)
    return 'disabled' unless verified_channels.include?(channel)

    flag = conversation.inbox.channel_type == 'Channel::Instagram' ? 'ENABLE_INSTAGRAM_CHANNEL_HUMAN_AGENT' : 'ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT'
    GlobalConfigService.load(flag, nil) ? 'human_agent_conflict' : 'verified'
  end

  def self.ad_referral?(message)
    referral = message.content_attributes['referral']
    referral.is_a?(Hash) && referral['source'] == 'ADS' && referral['type'] == 'OPEN_THREAD' &&
      referral['ad_id'].to_s.match?(/\A[1-9]\d*\z/)
  end

  def self.source_time(value)
    return unless value.is_a?(String) && value.match?(SOURCE_TIMESTAMP_FORMAT)

    time = Time.iso8601(value)
    time if SOURCE_MILLISECONDS.cover?((time.to_r * 1000).to_i)
  rescue ArgumentError
    nil
  end

  # Incoming evidence from the other conversations of each conversation's contact thread, bounded to as_of, in one
  # query. Every requested conversation gets an entry, empty when it has no sibling incoming.
  def self.siblings(conversations, as_of)
    rows = sibling_rows(conversations, as_of)
    conversations.to_h do |conversation|
      thread = [conversation.account_id, conversation.inbox_id, conversation.contact_inbox_id]
      matches = rows.select { |row| row.first(3) == thread && row[3] != conversation.id }
      [conversation.id, matches.map { |row| Sibling.new(row[4], row[5], source_time(row[6])) }]
    end
  end

  def self.sibling_rows(conversations, as_of)
    threads = conversations.filter_map(&:contact_inbox_id).uniq
    return [] if threads.empty?

    source = "(#{CONTENT_ATTRIBUTES_SQL}) ->> 'meta_source_timestamp'"
    keys = %w[conversations.account_id conversations.inbox_id conversations.contact_inbox_id messages.conversation_id]
    Message.incoming.joins(:conversation).reorder(nil)
           .where(created_at: ..as_of, conversations: { account_id: conversations.map(&:account_id).uniq,
                                                        inbox_id: conversations.map(&:inbox_id).uniq, contact_inbox_id: threads })
           .group(*keys)
           .pluck(*keys, Arel.sql('MIN(messages.created_at)'), Arel.sql('(ARRAY_AGG(messages.id ORDER BY messages.created_at, messages.id))[1]'),
                  Arel.sql("MIN(CASE WHEN #{source} ~ '#{SOURCE_TIMESTAMP_SQL_FORMAT}' THEN #{source} END)"))
  end
  private_class_method :sibling_rows

  def self.verified_expiry(conversation, as_of)
    return unless entitlement(conversation) == 'verified'

    scope = conversation.messages.where(account_id: conversation.account_id).incoming.where(created_at: ..as_of)
    first = scope.reorder(:created_at, :id).first
    return unless first && ad_referral?(first)

    new(conversation: conversation, as_of: as_of, incoming: scope.to_a, entitlement: 'verified').perform(nil)[:ad_origin_expires_at]
  end

  # Native reply gate: the composer, CSAT and auto-resolve read Conversation#can_reply?, so they must see the same
  # verified window the CRM producers export.
  module ReplyWindow
    def can_reply?
      return true if super

      now = Time.current
      expires_at = Umi::Funnel::MetaAdOriginWindow.verified_expiry(@conversation, now)
      expires_at.present? && now < expires_at
    end
  end

  # `incoming` holds the conversation's incoming messages of every kind created at or before as_of.
  def initialize(conversation:, as_of:, incoming:, entitlement:, siblings: nil)
    @conversation = conversation
    @as_of = as_of
    @incoming = incoming
    @entitlement = entitlement
    @siblings = siblings
  end

  def perform(ordinary_expires_at)
    result = { ad_origin_extension: 'none', ad_origin_message_id: nil, ad_origin_at: nil, ad_origin_expires_at: nil,
               standard_expires_at: ordinary_expires_at, standard_window_source: ordinary_expires_at && 'channel_standard' }
    return result unless origin
    return result.merge(verified(ordinary_expires_at)) if verified?

    reference = origin_time || origin.created_at
    return result unless @as_of < reference + EXTENSION

    result.merge(ad_origin_extension: 'unverified', ad_origin_message_id: origin.id, ad_origin_at: reference)
  end

  private

  def verified(ordinary_expires_at)
    expires_at = origin_time + EXTENSION
    extended = ordinary_expires_at.nil? || expires_at > ordinary_expires_at
    { ad_origin_extension: 'verified', ad_origin_message_id: origin.id, ad_origin_at: origin_time, ad_origin_expires_at: expires_at,
      standard_expires_at: extended ? expires_at : ordinary_expires_at, standard_window_source: extended ? 'ad_origin_7d' : 'channel_standard' }
  end

  def origin
    return @origin if defined?(@origin)

    first = @incoming.min_by { |message| [message.created_at, message.id] } if META_CHANNEL_TYPES.include?(@conversation.inbox.channel_type)
    @origin = first if first && self.class.ad_referral?(first)
  end

  def origin_time
    return @origin_time if defined?(@origin_time)

    recorded = self.class.source_time(origin.content_attributes['meta_source_timestamp'])
    @origin_time = [recorded, origin.created_at].min if recorded && recorded <= @as_of
  end

  def verified?
    @entitlement == 'verified' && clean_origin? && origin_time.present? && thread_first? && !earlier_source_elsewhere?
  end

  def clean_origin?
    attributes = origin.content_attributes
    !origin.private? && !attributes['deleted'] && attributes['umi_recovered'] != true && origin.source_id.present?
  end

  # Any incoming before the ad message anywhere on the contact thread means the ad tap did not start the thread.
  def thread_first?
    @conversation.contact_inbox_id.present? &&
      siblings.none? { |sibling| ([sibling.first_at, sibling.first_id] <=> [origin.created_at, origin.id]).negative? }
  end

  # Webhooks are not delivered in order, so a message stored later may still carry an earlier Meta clock.
  def earlier_source_elsewhere?
    others = @incoming.reject { |message| message.id == origin.id }
                      .map { |message| self.class.source_time(message.content_attributes['meta_source_timestamp']) }
    (others + siblings.map(&:earliest_source_at)).compact.any? { |time| time < origin_time }
  end

  def siblings
    @siblings ||= self.class.siblings([@conversation], @as_of).fetch(@conversation.id)
  end
end
