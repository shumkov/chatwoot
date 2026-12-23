# frozen_string_literal: true

module Umi::Shumabit::AskSendJobRouting
  def perform(message_id)
    row = Umi::AskSend.find_by(message_id: message_id)
    return super unless row

    # The widget message commits as sent before native email continuity runs.
    return unless row.state == 'pending' || row.web_widget_saved?

    message = Message.find_by(id: message_id)
    return fail_missing_message(row) unless message

    # The native dispatcher can otherwise route a moved conversation to a channel outside the delivery guard.
    service = case row.channel_type
              when 'Channel::FacebookPage' then Facebook::SendOnFacebookService
              when 'Channel::FacebookPage/instagram_direct_message' then Instagram::Messenger::SendOnInstagramService
              else SendReplyJob::CHANNEL_SERVICES.fetch(row.channel_type)
              end
    service.new(message: message).perform
  end

  private

  def fail_missing_message(row)
    row.with_lock do
      row.update!(state: 'failed', reason: 'message_missing', operation_key: nil) if row.state == 'pending'
    end
  end
end
