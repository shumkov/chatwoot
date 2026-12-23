# frozen_string_literal: true

class Umi::Shumabit::SubmitAskSend
  DEFAULT_CAP = '20'

  def initialize(account:, sender:, payload:)
    @account = account
    @sender = sender
    @payload = payload
    @go_ref = payload['go_ref']
    @fingerprint = Digest::SHA256.hexdigest(
      Umi::Shumabit::SelectionOptions.canonical_json(payload.values_at('kind', 'target', 'anchor', 'recipient', 'subject', 'body'))
    )
  end

  def perform
    return check_and_submit(preview: true) if @payload['dry_run'] == true

    @account.with_lock('FOR NO KEY UPDATE') { check_and_submit(preview: false) }
  end

  private

  def check_and_submit(preview:)
    existing = ledger.find_by(go_ref: @go_ref)
    return read_existing(existing) if existing

    raise Umi::Shumabit::AskSendTarget::Refused, 'hourly_cap' if at_cap?
    raise Umi::Shumabit::AskSendTarget::Refused, 'invalid_dry_run' unless [nil, true, false].include?(@payload['dry_run'])

    target = Umi::Shumabit::AskSendTarget.new(@account, @payload, locked: !preview)
    target.verify!(@sender) do |key|
      raise Umi::Shumabit::AskSendTarget::Refused, 'already_used' if ledger.exists?(operation_key: key)
    end

    preview ? { state: 'preview', content_sha256: body_digest } : persist!(target)
  rescue Umi::Shumabit::AskSendTarget::Refused => e
    refuse(e.message, preview: preview)
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    refuse('creation_refused', preview: preview)
  end

  def read_existing(row)
    return row.receipt if row.state == 'fenced' || row.fingerprint == @fingerprint

    { go_ref: @go_ref, state: 'refused', reason: 'fingerprint_mismatch' }
  end

  def at_cap?
    setting = ENV.fetch('UMI_SHUMABIT_ASK_SEND_HOURLY_CAP', DEFAULT_CAP)
    cap = setting.match?(/\A\d+\z/) ? setting.to_i : 0
    ledger.where.not(message_id: nil).where(created_at: 1.hour.ago..).count >= cap
  end

  def refuse(reason, preview:)
    return { state: 'refused', reason: reason } if preview

    row = ledger.create!(go_ref: @go_ref, fingerprint: @fingerprint, state: 'refused', reason: reason)
    Rails.logger.error("[umi-ask-send] hourly_cap account_id=#{@account.id} ask_send_id=#{row.id}") if reason == 'hourly_cap'
    row.receipt
  end

  # Roll back the conversation and message together if a creation check fails; the account lock
  # stays held so the refusal can replace the rolled-back row before any replay can enter.
  def persist!(target)
    Umi::AskSend.transaction(requires_new: true) do
      row = ledger.create!(go_ref: @go_ref, fingerprint: @fingerprint, operation_key: target.operation_key, state: 'pending',
                           content_sha256: body_digest, recipient: @payload['recipient'], subject: @payload['subject'],
                           inbox_id: target.inbox.id, contact_id: target.contact.id)
      conversation = target.create_conversation!
      message = create_message!(conversation, target.inbox)
      attributes = { conversation_id: conversation.id, message_id: message.id, channel_type: Umi::Shumabit::AskSendPolicy.transport(conversation) }
      attributes.merge!(state: 'sent', proof: { type: Umi::AskSend::WEB_WIDGET_SAVED }, sent_at: Time.current) if target.inbox.web_widget?
      row.update!(attributes)
      row.receipt
    end
  end

  def create_message!(conversation, inbox)
    body = @payload.fetch('body')
    message = conversation.messages.create!(account: @account, inbox: inbox, sender: @sender, content: body,
                                            message_type: :outgoing, content_type: :text, private: false)
    outbound = inbox.email? || inbox.web_widget? ? message.content : message.outgoing_content
    if message.content != body || !Umi::Shumabit::AskSendPolicy.exact_body?(body, inbox, outbound)
      raise Umi::Shumabit::AskSendTarget::Refused, 'rendered_text_changed'
    end

    message
  end

  def body_digest
    Digest::SHA256.hexdigest(@payload.fetch('body'))
  end

  def ledger
    Umi::AskSend.where(account_id: @account.id)
  end
end
