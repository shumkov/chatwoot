# frozen_string_literal: true

# rubocop:disable Metrics/AbcSize, Metrics/ClassLength
class Umi::Funnel::OperatorQueue
  InvalidParameters = Class.new(ArgumentError)
  StaleRevision = Class.new(StandardError)
  COLLABORATION_LABEL = 'collaboration-pending'
  TIMEZONE = 'Asia/Bangkok'
  PAGE_SIZE = 50
  CHANNELS = %w[Channel::FacebookPage Channel::Instagram Channel::Line Channel::Whatsapp Channel::Email Channel::WebWidget
                Channel::Telegram Channel::Sms Channel::TwilioSms].freeze
  MESSAGE_FIELDS = %i[id account_id conversation_id inbox_id created_at message_type content_type private status sender_type sender_id
                      source_id].freeze
  PAYMENT_FIELDS = %w[classification review_reasons currency original_order_value current_order_value captured refunded net_cash
                      last_payment_at order_created_at order_updated_at paid_basket paid_history_unknown identity_hold].freeze

  def initialize(account_id:, since:, as_of: nil)
    @account_id = account_id
    @since = activation_time(since)
    @as_of = as_of || Time.current
    @fixed_as_of = as_of.present?
    raise InvalidParameters, 'Invalid activation boundary' unless @since && @since <= @as_of

    @inbox_ids = Umi::Funnel::ConversationClassifier.inbox_ids
    raise ActiveRecord::RecordNotFound unless Umi::Funnel::Configuration.account_ids.include?(@account_id)
  end

  def index(after_id: 0, through_id: nil)
    after_id = cursor(after_id)
    through_id = cursor(through_id) unless through_id.nil?
    snapshot do
      through_id ||= Account.find(@account_id).conversations.maximum(:id) || 0
      conversations = candidates.where(id: (after_id + 1)..through_id).order(:id).limit(PAGE_SIZE + 1).to_a
      more = conversations.size > PAGE_SIZE
      conversations = conversations.first(PAGE_SIZE)
      load_context(conversations)
      envelope.merge(timezone: TIMEZONE, business_open: business_open?, through_id: through_id,
                     next_after_id: more ? conversations.last.id : nil, coverage: coverage,
                     conversations: conversations.map { |conversation| row(conversation) })
    end
  end

  def show(display_id)
    snapshot do
      conversation = candidates.find_by!(display_id: display_id)
      load_context([conversation], detail: true)
      envelope.merge(conversation: row(conversation).merge(messages: message_rows(conversation), customer: customer(conversation),
                                                           commerce: commerce(conversation)))
    end
  end

  def collaboration_projection(display_id)
    snapshot do
      conversation = Account.find(@account_id).conversations.find_by!(display_id: display_id)
      envelope.merge(projection: projection(conversation))
    end
  end

  def project_collaboration(display_id, expected_revision:, member:) # rubocop:disable Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    raise InvalidParameters, 'Membership must be a boolean' unless [true, false].include?(member)

    account = Account.find(@account_id)
    # Match account-scoped privacy lock order and read evidence after acquiring the locks.
    # A repeatable-read snapshot taken before the lock can miss a newly committed message.
    account.with_lock('FOR NO KEY UPDATE') do
      conversation = account.conversations.find_by!(display_id: display_id)
      conversation.with_lock do
        @as_of = Time.current unless @fixed_as_of
        state = projection(conversation)
        if state[:excluded]
          raise StaleRevision unless member == false && expected_revision == state[:projection_revision]
        else
          raise StaleRevision unless expected_revision == revision(conversation)
        end
        if member
          label = account.labels.find_or_initialize_by(title: COLLABORATION_LABEL)
          label.update!(show_on_sidebar: true, color: label.color.presence || '#64748b')
          conversation.add_labels([COLLABORATION_LABEL])
        else
          conversation.remove_umi_labels!([COLLABORATION_LABEL])
        end
        envelope.merge(projection: projection(conversation.reload), revision: state[:excluded] ? nil : revision(conversation))
      end
    end
  end

  private

  def projection(conversation) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    labels = conversation.label_list.sort
    reason = if conversation.contact.additional_attributes['umi_profile_redacted'].to_s == 'true'
               'redacted'
             elsif labels.include?('spam')
               'spam'
             elsif conversation.snoozed? && (conversation.snoozed_until.nil? || conversation.snoozed_until > @as_of)
               'snoozed'
             elsif !candidates.exists?(id: conversation.id)
               'inactive'
             else
               load_context([conversation])
               'inactive' unless active_since(conversation)
             end
    state = { id: conversation.id, display_id: conversation.display_id, status: conversation.status,
              snoozed_until: conversation.snoozed_until&.utc&.iso8601(6), excluded: reason.present?,
              exclusion_reason: reason, member: labels.include?(COLLABORATION_LABEL) }
    inputs = [state, conversation.inbox_id, conversation.contact_id, labels, @inbox_ids, @since.utc.iso8601(6)]
    state.merge(projection_revision: "projection:#{Digest::SHA256.hexdigest(inputs.to_json)}")
  end

  def activation_time(value)
    return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)

    raise InvalidParameters, 'Activation boundary requires an ISO8601 timezone' unless value.to_s.match?(/(?:Z|[+-]\d{2}:\d{2})\z/)

    Time.iso8601(value)
  rescue ArgumentError
    raise InvalidParameters, 'Invalid activation boundary'
  end

  def cursor(value)
    raise InvalidParameters, 'Invalid cursor' unless value.to_s.match?(/\A(?:0|[1-9]\d*)\z/)

    value.to_i
  end

  def snapshot
    connection = ApplicationRecord.connection
    isolation = connection.transaction_open? ? nil : :repeatable_read
    ApplicationRecord.transaction(isolation: isolation) do
      raise 'Operator queue requires repeatable-read isolation' unless connection.select_value('SHOW transaction_isolation') == 'repeatable read'

      yield
    end
  end

  def candidates
    scope = Conversation.where(account_id: @account_id, inbox_id: @inbox_ids).joins(:contact, :inbox)
                        .where(inboxes: { channel_type: CHANNELS })
                        .where("COALESCE(contacts.additional_attributes ->> 'umi_profile_redacted', 'false') != 'true'")
                        .where.not(id: Conversation.tagged_with('spam').select(:id))
    scope.where(status: %i[open pending snoozed]).or(scope.where(status: :resolved, updated_at: @since..))
         .preload(:contact, :assignee, inbox: :channel)
  end

  def load_context(conversations, detail: false) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    ids = conversations.map(&:id)
    fields = MESSAGE_FIELDS + message_metadata + [Arel.sql("md5(COALESCE(content, '')) AS content_digest")]
    fields += [:content] if detail
    messages = Message.where(conversation_id: ids, created_at: ..@as_of)
                      .select(*fields).reorder(:created_at, :id).preload(:sender, :inbox).to_a
    @messages = messages.group_by(&:conversation_id)
    load_human_responses
    load_windows(conversations)
    @resolved_at = ReportingEvent.where(account_id: @account_id, conversation_id: ids, name: 'conversation_resolved',
                                        event_end_time: ..@as_of).group(:conversation_id).maximum(:event_end_time)
    @attachments = Attachment.where(message_id: messages.map(&:id)).order(:id).to_a.group_by(&:message_id)
    @orders = Umi::ShopifyOrderAttribution.where(account_id: @account_id, conversation_id: ids, redacted_at: nil)
                                          .order(:id).to_a.group_by(&:conversation_id)
    @drafts = Umi::ShopifyDraftLink.where(account_id: @account_id, conversation_id: ids, redacted_at: nil)
                                   .order(:id).to_a.group_by(&:conversation_id)
    orders = @orders.values.flatten
    @financial = Umi::ShopifyOrderFinancialState.where(account_id: @account_id, shopify_order_id: orders.map(&:shopify_order_id), redacted_at: nil)
                                                .order(:id).to_a.index_by { |state| [state.shop_domain, state.shopify_order_id] }
  end

  def load_human_responses
    @human_responses = @messages.each_value.with_object({}) do |thread, responses|
      responses.merge!(Umi::ExternalEchoSequence.human_responses(thread))
    end
  end

  def load_windows(conversations)
    @window_policies = conversations.uniq { |conversation| window_key(conversation) }.to_h do |conversation|
      [window_key(conversation), Umi::Funnel::MessageWindow.policy_for(conversation)]
    end
    @ad_origin_siblings = Umi::Funnel::MetaAdOriginWindow.siblings(conversations.select { |conversation| ad_origin?(conversation) }, @as_of)
    @future_incoming_ids = if @fixed_as_of
                             []
                           else
                             Message.where(account_id: @account_id, conversation_id: conversations.map(&:id)).incoming
                                    .where('created_at > ?', @as_of).reorder(nil).distinct.pluck(:conversation_id)
                           end
  end

  # Only a verified channel whose conversation opens with an ad referral needs contact-thread evidence.
  def ad_origin?(conversation)
    first = Array(@messages[conversation.id]).find(&:incoming?)
    @window_policies.fetch(window_key(conversation))[:ad_origin_entitlement] == 'verified' && first.present? &&
      Umi::Funnel::MetaAdOriginWindow.ad_referral?(first)
  end

  def message_metadata
    # Message's store coder wraps its JSON as a string; select only timer, ad-origin and draft-note facts, never
    # embedded email bodies or draft marker content.
    attributes = "CASE WHEN json_typeof(content_attributes) = 'string' THEN (content_attributes #>> '{}')::json ELSE content_attributes END"
    keys = %w[deleted umi_recovered external_created_at automation_rule_id external_echo auto_reply shumabit_bridge referral meta_source_timestamp]
    pairs = keys.map { |key| "'#{key}', (#{attributes}) -> '#{key}'" }
    pairs << "'email', json_build_object('auto_reply', (#{attributes}) #> '{email,auto_reply}')"
    pairs << "'shumabit_draft_object', json_typeof((#{attributes}) -> 'shumabit_draft') = 'object'"
    [Arel.sql("to_json(json_build_object(#{pairs.join(', ')})::text) AS content_attributes"),
     Arel.sql("jsonb_build_object('campaign_id', additional_attributes -> 'campaign_id') AS additional_attributes")]
  end

  def envelope
    { schema_version: 1, account_id: @account_id, as_of: @as_of.utc.iso8601(6),
      capabilities: { message_window_version: 1, ad_origin_window_version: 1 } }
  end

  def coverage
    { inbox_ids: @inbox_ids, scope: 'configured_text_inboxes', since: @since.utc.iso8601(6),
      business_hours: { basis: 'daily_operator_schedule', timezone: TIMEZONE, opens_at: '09:00', closes_at: '21:00' },
      limitations: %w[ad_comments_not_verified attachments_not_interpreted current_persisted_context_not_live_commerce] }
  end

  def row(conversation)
    waiting, chronology = waiting(conversation)
    { id: conversation.id, display_id: conversation.display_id, inbox_id: conversation.inbox_id, status: conversation.status,
      snoozed_until: conversation.snoozed_until&.utc&.iso8601(6), assignee_name: conversation.assignee&.name,
      sales_status: conversation.custom_attributes['umi_sales_status'], labels: conversation.label_list.sort, revision: revision(conversation),
      active_since: active_since(conversation), waiting: waiting, chronology: chronology,
      message_window: message_window(conversation) }.merge(resolution(conversation))
  end

  def message_window(conversation)
    Umi::Funnel::MessageWindow.new(conversation: conversation, as_of: @as_of,
                                   messages: Array(@messages[conversation.id]), policy: @window_policies.fetch(window_key(conversation)),
                                   historical: @fixed_as_of, future_incoming: @future_incoming_ids.include?(conversation.id),
                                   ad_origin_siblings: @ad_origin_siblings[conversation.id]).perform
  end

  def window_key(conversation)
    [conversation.inbox_id, Umi::Funnel::MetaAdOriginWindow.messaging_channel(conversation)]
  end

  def active_since(conversation) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    message = visible_messages(conversation).find do |item|
      next false if item.created_at < @since || item.private? || item.content_attributes['umi_recovered'] == true

      (item.incoming? && !item.auto_reply_email?) || (item.outgoing? && !item.send(:bot_response?) && @human_responses.fetch(item.id))
    end
    message&.created_at&.utc&.iso8601(6)
  end

  def revision(conversation)
    messages = visible_messages(conversation)
    inputs = [conversation.attributes.slice('id', 'display_id', 'inbox_id', 'contact_id', 'status', 'snoozed_until', 'assignee_id'),
              conversation.custom_attributes['umi_sales_status'], conversation.contact.additional_attributes['umi_klaviyo_profile_id'],
              conversation.inbox.channel_type, conversation.assignee&.name, @inbox_ids, CHANNELS,
              conversation.label_list.reject { |label| label == COLLABORATION_LABEL }.sort,
              message_rows(conversation, digest_content: true), messages.map(&:auto_reply_email?),
              customer(conversation), commerce(conversation), resolution(conversation), @since.utc.iso8601(6)]
    Digest::SHA256.hexdigest(inputs.to_json)
  end

  def waiting(conversation) # rubocop:disable Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    waiting = nil
    first_response = true
    chronology = 'available'
    evidence = []
    boundary = resolution(conversation)
    visible_messages(conversation).each do |message|
      next if message.private? || (!message.incoming? && !message.outgoing?)

      recovered = message.content_attributes['umi_recovered'] == true
      if message.incoming? && !message.auto_reply_email?
        if recovered
          chronology = 'unverifiable' unless waiting
        elsif message.created_at >= @since && after_resolution?(message, boundary)
          # A live incoming establishes a verifiable lower bound even if earlier imports have no reliable timestamp.
          chronology = 'available'
          evidence << [message.id, message[:content_digest]]
          waiting ||= { message_id: message.id, started_at: message.created_at.utc.iso8601(6),
                        business_seconds: business_seconds(message.created_at), first_response: first_response }
        end
      elsif successful_human?(message)
        waiting = nil
        evidence = []
        chronology = recovered ? 'unverifiable' : 'available'
        first_response = false
      end
    end
    waiting = nil if conversation.resolved?
    if waiting
      waiting[:message_ids] = evidence.map(&:first)
      waiting[:evidence_key] = Digest::SHA256.hexdigest(evidence.to_json)
    end
    [waiting, chronology]
  end

  def resolution(conversation) # rubocop:disable Metrics/CyclomaticComplexity
    timestamp = conversation.additional_attributes['umi_operator_resolved_at']
    message_id = conversation.additional_attributes['umi_operator_resolved_message_id']
    stamped_at = Time.iso8601(timestamp) if timestamp.present?
    event_at = @resolved_at[conversation.id]
    # Reporting dispatch can cross a second after the save; the synchronous message boundary stays authoritative.
    if stamped_at && message_id.is_a?(Integer) && message_id >= 0 && stamped_at <= @as_of
      return { resolved_at: stamped_at.utc.iso8601(6), resolved_message_id: message_id }
    end

    { resolved_at: event_at&.utc&.iso8601(6), resolved_message_id: nil }
  end

  def after_resolution?(message, boundary)
    return message.id > boundary[:resolved_message_id] if boundary[:resolved_message_id]

    boundary[:resolved_at].nil? || message.created_at > Time.iso8601(boundary[:resolved_at])
  end

  def successful_human?(message)
    message.outgoing? && !message.private? && !message.failed? && !message.send(:bot_response?) && @human_responses.fetch(message.id)
  end

  def visible_messages(conversation)
    Array(@messages[conversation.id]).reject { |message| message.content_attributes['deleted'] || shumabit_draft_note?(message) }
  end

  # Drafts and their companion notes are generated suggestions. Require the marker and a trusted author at the note's
  # timestamp because staff can also write from the same User account.
  def shumabit_draft_note?(message)
    return false unless message.private? && message.outgoing? && message.sender_type == 'User' &&
                        Umi::ShumabitReply::Evidence.bridge_author?(message, *bridge_authors)

    attributes = message.content_attributes
    bridge_marker = attributes['shumabit_bridge']
    return bridge_marker['companion'] == true if bridge_marker.is_a?(Hash)

    bridge_marker == true && attributes['shumabit_draft_object'] == true
  end

  def bridge_authors
    @bridge_authors ||= [Umi::ShumabitReply::Configuration.bridge_user_id, Umi::ShumabitReply::Configuration.bridge_author_intervals]
  end

  def message_rows(conversation, digest_content: false)
    visible_messages(conversation).map do |message|
      { id: message.id, created_at: message.created_at.utc.iso8601(6), direction: message.message_type, private: message.private?,
        delivery_status: message.failed? ? 'failed' : 'sent',
        human: @human_responses.fetch(message.id) && !message.send(:bot_response?),
        auto_reply: message.auto_reply_email?,
        content: digest_content ? message[:content_digest] : message.content.to_s,
        attachment_types: Array(@attachments[message.id]).map(&:file_type),
        recovered: message.content_attributes['umi_recovered'] == true,
        source_created_at: message.content_attributes['external_created_at'] }
    end
  end

  def customer(conversation)
    contact = conversation.contact
    sync = contact.additional_attributes.fetch('umi_klaviyo_sync', {})
    { facts: contact.custom_attributes.slice(*Umi::Funnel::Configuration::CONTACT_FIELDS),
      identity: contact.additional_attributes['umi_klaviyo_profile_id'].present? ? 'resolved' : 'unresolved',
      sync: sync.slice('status', 'payment_snapshot_at', 'buyer_lifecycle', 'segments', 'service', 'revision'),
      sync_error: sync['error'].present?, basis: 'persisted_customer_context' }
  end

  def commerce(conversation)
    orders = Array(@orders[conversation.id]).select { |link| link.contact_id == conversation.contact_id }
    drafts = Array(@drafts[conversation.id]).select { |link| link.contact_id == conversation.contact_id }
    { basis: 'persisted_shopify_reconciliation_not_live_verification', orders: orders.map { |link| order_context(link) },
      drafts: drafts.map { |link| link.attributes.slice('shopify_draft_id', 'shopify_order_id', 'name', 'status', 'last_checked_at', 'updated_at') } }
  end

  def order_context(link)
    state = @financial[[link.shop_domain, link.shopify_order_id]]
    { order_id: link.shopify_order_id, name: link.shopify_order_name, attribution_state: link.attribution_state,
      linked_at: link.linked_at, updated_at: link.updated_at,
      payment: state && { facts: state.snapshot.slice(*PAYMENT_FIELDS), reconciled_at: state.reconciled_at,
                          requested_at: state.reconciliation_requested_at, error: state.last_error.present? } }
  end

  def business_open?
    (9...21).cover?(@as_of.in_time_zone(TIMEZONE).hour)
  end

  def business_seconds(start)
    from = start.in_time_zone(TIMEZONE)
    to = @as_of.in_time_zone(TIMEZONE)
    days = (to.to_date - from.to_date).to_i
    first_elapsed = (from - from.change(hour: 9)).clamp(0, 12.hours)
    last_elapsed = (to - to.change(hour: 9)).clamp(0, 12.hours)
    # Bangkok's daily schedule has no DST: whole days contribute exactly twelve hours.
    (days * 12.hours) + last_elapsed - first_elapsed
  end
end
# rubocop:enable Metrics/AbcSize, Metrics/ClassLength
