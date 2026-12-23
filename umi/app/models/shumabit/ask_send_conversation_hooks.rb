# frozen_string_literal: true

module Umi::Shumabit::AskSendConversationHooks
  extend ActiveSupport::Concern

  included do
    before_create :serialize_ask_email_thread, prepend: true
  end

  private

  def serialize_ask_email_thread
    return unless account_id == 1 && Umi::Shumabit::AskSendPolicy.sends_enabled? && inbox.email?

    # New email threads share the contact lock even when they belong to different email inboxes.
    Contact.lock('FOR NO KEY UPDATE').find(contact_id)
  end
end
