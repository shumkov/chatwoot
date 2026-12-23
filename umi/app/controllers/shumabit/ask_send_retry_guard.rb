# frozen_string_literal: true

module Umi::Shumabit::AskSendRetryGuard
  def retry
    ask_message_ids = Umi::AskSend.where(account_id: @conversation.account_id).select(:message_id)
    return head :unprocessable_entity if @conversation.messages.where(id: ask_message_ids).exists?(id: params[:id])

    super
  end
end
