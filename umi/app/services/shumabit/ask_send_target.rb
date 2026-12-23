# frozen_string_literal: true

class Umi::Shumabit::AskSendTarget
  class Refused < StandardError; end

  attr_reader :inbox, :contact, :conversation, :operation_key

  def initialize(account, payload, locked:)
    @account = account
    @locked = locked
    @kind, @target, @anchor, @recipient, @subject, @body = payload.values_at('kind', 'target', 'anchor', 'recipient', 'subject', 'body')
  end

  def verify!(sender)
    raise Refused, 'sending_disabled' unless Umi::Conversations::BridgePublicSendGuard.applies?(sender)

    load_target!
    verify_destination!
    verify_text!
    verify_conversation! if conversation
    @operation_key = operation_key!
    yield @operation_key
    verify_anchor!
  end

  def create_conversation!
    return conversation if conversation

    contact_inbox = ContactInbox.create_or_find_by!(inbox_id: inbox.id, source_id: @recipient) { |row| row.contact = contact }
    raise Refused, 'destination_changed' unless contact_inbox.contact_id == contact.id

    verify_no_email_thread!
    @conversation = @account.conversations.create!(contact: contact, inbox: inbox, contact_inbox: contact_inbox, status: :open,
                                                   additional_attributes: { 'mail_subject' => @subject })
    verify_conversation!
    conversation
  end

  private

  def load_target!
    raise Refused, 'invalid_target' unless @target.is_a?(Hash)

    @inbox = @account.inboxes.find_by(id: id!(@target['inbox_id']))
    raise Refused, 'invalid_target' unless inbox
    raise Refused, 'web_widget' if inbox.web_widget?
    raise Refused, 'inbox_disabled' unless Umi::Shumabit::AskSendPolicy.inbox_enabled?(inbox.id)
    raise Refused, 'unsupported_channel' unless Umi::Shumabit::AskSendPolicy::SUPPORTED.include?(inbox.channel_type)

    load_contact!
    load_conversation!
  end

  def load_contact!
    @contact = @account.contacts.lock(@locked).find_by(id: id!(@target['contact_id']))
    raise Refused, 'contact_unavailable' if Umi::ShumabitReply::Evidence.redacted?(contact) || contact.blocked?

    canaries = Umi::Shumabit::SelectionConfiguration.ids('UMI_SHUMABIT_ASK_SEND_CANARY_CONTACT_IDS')
    raise Refused, 'contact_disabled' if canaries&.exclude?(contact.id)
  end

  def load_conversation!
    if @kind == 'email_new'
      raise Refused, 'invalid_target' unless @target['conversation_id'].nil? && @anchor.nil?

      return
    end

    scope = @account.conversations.where(inbox: inbox, contact: contact)
    @conversation = scope.lock(@locked).find_by(id: id!(@target['conversation_id']))
    raise Refused, 'invalid_target' unless conversation
  end

  def verify_destination!
    if inbox.email?
      verify_email_fields!
    else
      raise Refused, 'invalid_kind' unless @kind == 'reply' && @subject.nil?
    end

    actual = Umi::Shumabit::AskSendPolicy.destination(inbox, contact, conversation)
    raise Refused, 'destination_changed' unless actual.present? && @recipient == actual
  end

  def verify_email_fields!
    raise Refused, 'invalid_kind' unless %w[email_reply email_new].include?(@kind)
    raise Refused, 'invalid_recipient' unless @recipient.is_a?(String) && URI::MailTo::EMAIL_REGEXP.match?(@recipient)
    raise Refused, 'invalid_subject' unless @subject.is_a?(String) && @subject.match?(/\A[^[:cntrl:]]{1,255}\z/) && @subject.strip == @subject
  end

  def verify_text!
    policy = Umi::Shumabit::AskSendPolicy
    reason = policy.text_refusal(@body, inbox)
    raise Refused, reason if reason

    raise Refused, 'rendered_text_changed' unless policy.exact_body?(@body, inbox, policy.outbound_body(@body, inbox))
  end

  def verify_conversation!
    raise Refused, 'conversation_closed' unless conversation.open?
    raise Refused, 'recruitment' if conversation.label_list.include?('recruitment')
    raise Refused, 'window_closed' unless Umi::Shumabit::AskSendPolicy.window_open?(conversation)
  end

  def operation_key!
    case @kind
    when 'reply'
      "reply:#{anchor_id!('draft_note_id')}"
    when 'email_reply'
      "email_reply:#{anchor_id!('tail_message_id')}"
    when 'email_new'
      "email_new:#{Digest::SHA256.hexdigest(JSON.generate([contact.id, @subject, @body]))}"
    end
  end

  def anchor_id!(field)
    raise Refused, 'invalid_anchor' unless @anchor.is_a?(Hash)

    id!(@anchor[field])
  end

  def verify_anchor!
    case @kind
    when 'reply' then verify_draft!
    when 'email_reply' then verify_tail!
    when 'email_new' then verify_no_email_thread!
    end
  end

  def verify_draft!
    note_id = @anchor['draft_note_id']
    note = conversation.messages.lock(@locked).find_by(id: note_id)
    raise Refused, 'no_target' unless note

    binding = Umi::Shumabit::TargetBinding.new(conversation, [note_id, nil]).ask_binding(definite_failures.pluck(:message_id))
    raise Refused, binding['invalid'] if binding.key?('invalid')
    raise Refused, 'target_changed' unless @anchor.slice(*binding.keys) == binding

    verify_members!(Umi::Shumabit::Selection.marker(note))
  end

  def verify_members!(marker)
    ids = marker['covered_message_ids'] | Array(marker['origin_covered_message_ids'])
    scope = conversation.messages.incoming.where(private: false, sender_type: 'Contact').reorder(:id).lock(@locked)
    rows = scope.where(id: ids).to_a
    raise Refused, 'member_deleted' if rows.size != ids.size || rows.any? { |row| row.content_attributes['deleted'] == true }

    raise Refused, 'member_changed' unless @anchor['member_sha256'] == member_digests(rows)
  end

  def member_digests(rows)
    rows.to_h { |row| [row.id.to_s, Digest::SHA256.hexdigest(row.content.to_s)] }
  end

  def verify_tail!
    scope = conversation.messages.where(private: false).where.not(message_type: :activity).reorder(created_at: :desc, id: :desc)
    tail = scope.where.not(id: definite_failures.select(:message_id)).lock(@locked).first
    raise Refused, 'tail_changed' unless tail&.id == @anchor['tail_message_id'] && tail.content_attributes['deleted'] != true
  end

  def definite_failures
    Umi::AskSend.where(conversation_id: conversation.id, state: 'failed', operation_key: nil).where.not(message_id: nil)
  end

  def verify_no_email_thread!
    raise Refused, 'conversation_closed' if inbox.active_bot?

    email_inboxes = @account.inboxes.where(channel_type: 'Channel::Email')
    threads = contact.conversations.where(inbox: email_inboxes)
    existing = @locked ? threads.reorder(:id).lock.any?(&:open?) : threads.open.exists?
    raise Refused, 'email_thread_exists' if existing
  end

  def id!(value)
    return value if Umi::Shumabit::SelectionOptions.id?(value)

    raise Refused, 'invalid_id'
  end
end
