# frozen_string_literal: true

module Umi::Shumabit::AskSendMessageHooks
  extend ActiveSupport::Concern

  included do
    before_create :serialize_ask_message_insert, prepend: true
    after_update_commit :record_ask_delivery_failure, if: -> { saved_change_to_status? && failed? }
  end

  private

  def serialize_ask_message_insert
    return unless account_id == 1 && Umi::Shumabit::SelectionConfiguration.guard? && Umi::Shumabit::AskSendPolicy.inbox_enabled?(inbox_id)

    # Public replies and new draft notes must enter on one side of the approval's freshness check.
    Conversation.lock('FOR NO KEY UPDATE').find(conversation_id)
  end

  def record_ask_delivery_failure
    row = Umi::AskSend.find_by(message_id: id, state: 'sent')
    return unless row

    row.with_lock do
      row.update!(state: 'failed', reason: 'delivery_unconfirmed') if row.state == 'sent'
    end
  end
end
