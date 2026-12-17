# frozen_string_literal: true

# UMI patch: while UMI_BRIDGE_PUBLIC_SEND_GUARD is on, the Shumabit bridge user cannot send a public message through
# the native builder, message create, conversation create or retry. Rationale:
# umi/app/controllers/conversations/bridge_public_send_guard.rb.
#
# Fail loud if upstream moves anything the guard relies on: a silently missing guard would let the bridge credential
# reach customers.
Rails.application.config.to_prepare do
  guard = Umi::Conversations::BridgePublicSendGuard
  builder = Messages::MessageBuilder
  raise 'UMI bridge public send guard: message builder changed' unless builder.method_defined?(:perform)

  messages = Api::V1::Accounts::Conversations::MessagesController
  raise 'UMI bridge public send guard: native message creation changed' unless messages.method_defined?(:create) && messages.method_defined?(:retry)

  conversations = Api::V1::Accounts::ConversationsController
  raise 'UMI bridge public send guard: native conversation creation changed' unless conversations.method_defined?(:create)

  builder.prepend(guard::Builder) unless builder < guard::Builder
  # Prepended last, so it runs first: a bridge public reply that starts with a staff command is the bridge's 403, not
  # the staff command guard's 422.
  staff_guard = Umi::Conversations::StaffCommandReplyGuard
  messages.prepend(staff_guard) unless messages < staff_guard
  messages.prepend(guard::Messages) unless messages < guard::Messages
  raise 'UMI bridge public send guard: another hook runs before the guard' unless messages.ancestors.first == guard::Messages

  conversations.prepend(guard::Conversations) unless conversations < guard::Conversations
end
