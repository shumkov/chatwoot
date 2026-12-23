# frozen_string_literal: true

class Umi::Shumabit::AskSendDelivery
  attr_reader :body, :recipient, :row

  def initialize(row, message)
    @row = row
    @message = message
  end

  def claim!
    row.with_lock do
      next false unless row.state == 'pending'

      reason = claim_refusal
      if reason
        row.update!(state: 'failed', reason: reason, operation_key: nil)
        Messages::StatusUpdateService.new(@message, 'failed', reason).perform unless reason == 'message_missing'
        next false
      end

      row.update!(state: 'claimed')
      true
    end
  end

  def record_result!(proof, rejection:)
    row.with_lock do
      next unless row.state == 'claimed'

      @message.reload
      if rejection || @message.failed?
        row.record_message_failure!(@message.external_error, rejection: rejection)
      elsif proof
        row.update!(state: 'sent', proof: proof, sent_at: Time.current)
      else
        row.record_message_failure!(nil)
        Messages::StatusUpdateService.new(@message, 'failed', row.reason).perform
      end
    end
  end

  def unconfirmed!(error)
    Rails.logger.error("[umi-ask-send] delivery_unconfirmed ask_send_id=#{row.id} error_class=#{error.class}")
    row.with_lock do
      next unless row.state == 'claimed'

      message = Message.find_by(id: row.message_id)
      if message&.failed? && message.external_error.present?
        row.record_message_failure!(message.external_error)
      else
        row.record_message_failure!(nil)
        Messages::StatusUpdateService.new(message, 'failed', row.reason).perform if message
      end
    end
  end

  private

  def claim_refusal
    @message.reload
    refusal
  rescue ActiveRecord::RecordNotFound
    'message_missing'
  end

  def refusal
    conversation = @message.conversation
    inbox = conversation&.inbox
    return 'target_changed' unless inbox && target_matches?(conversation, inbox)
    return 'message_changed' unless approved_message?

    live_refusal(conversation) || content_refusal(conversation, inbox)
  end

  def live_refusal(conversation)
    contact = conversation.contact
    return 'contact_unavailable' if Umi::ShumabitReply::Evidence.redacted?(contact) || contact.blocked?
    return 'conversation_closed' unless conversation.open?
    return 'recruitment' if conversation.label_list.include?('recruitment')
    return 'window_closed' unless Umi::Shumabit::AskSendPolicy.window_open?(conversation)

    nil
  end

  def content_refusal(conversation, inbox)
    policy = Umi::Shumabit::AskSendPolicy
    @recipient = policy.destination(inbox, conversation.contact, conversation)
    return 'destination_changed' unless recipient.present? && recipient == row.recipient

    @body = inbox.email? ? @message.content : @message.outgoing_content
    return 'body_changed' unless Digest::SHA256.hexdigest(@message.content.to_s) == row.content_sha256 &&
                                 policy.exact_body?(@message.content, inbox, body)

    nil
  end

  def target_matches?(conversation, inbox)
    conversation.id == row.conversation_id && conversation.contact_id == row.contact_id &&
      @message.account_id == row.account_id && @message.inbox_id == row.inbox_id &&
      inbox.id == row.inbox_id && Umi::Shumabit::AskSendPolicy.transport(conversation) == row.channel_type
  end

  def approved_message?
    @message.outgoing? && @message.text? && !@message.private? && !@message.failed? &&
      @message.source_id.blank? && @message.content_attributes['deleted'] != true && @message.attachments.empty?
  end
end
