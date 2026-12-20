# frozen_string_literal: true

# Load after product retries and before Shumabit. The bridge stays outermost, then
# HR refusals take precedence over staff command errors and product card retries.
Rails.application.config.to_prepare do
  guard = Umi::Conversations::HrBotPublicSendGuard
  guard.user_id # Reject ambiguous or malformed configuration at boot.

  builder = Messages::MessageBuilder
  messages = Api::V1::Accounts::Conversations::MessagesController
  conversations = Api::V1::Accounts::ConversationsController
  raise 'UMI HR bot guard: message builder changed' unless builder.public_instance_methods(false).include?(:perform)
  raise 'UMI HR bot guard: native message actions changed' unless ([:create, :retry] - messages.public_instance_methods(false)).empty?
  raise 'UMI HR bot guard: product retry hook missing' unless messages < Umi::Shopify::ProductRetry
  raise 'UMI HR bot guard: native conversation creation changed' unless conversations.public_instance_methods(false).include?(:create)
  raise 'UMI HR bot guard: contact inbox callback changed' unless conversations.private_instance_methods(false).include?(:contact_inbox)
  raise 'UMI HR bot guard: persisted label lookup changed' unless Conversation.method_defined?(:tags_on)

  staff_guard = Umi::Conversations::StaffCommandReplyGuard
  messages.prepend(staff_guard) unless messages < staff_guard
  messages.prepend(guard::Messages) unless messages < guard::Messages
  builder.prepend(guard::Builder) unless builder < guard::Builder
  conversations.prepend(guard::Conversations) unless conversations < guard::Conversations
  Conversation.include(guard::RecruitmentLabel) unless Conversation < guard::RecruitmentLabel
end
