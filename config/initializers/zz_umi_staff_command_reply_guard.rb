# frozen_string_literal: true

# UMI patch: a staff command typed as a public reply is refused instead of reaching the customer. Rationale:
# umi/app/controllers/conversations/staff_command_reply_guard.rb.
#
# Fail loud if upstream moves the native action this guards: a silently missing guard would send commands to customers.
Rails.application.config.to_prepare do
  controller = Api::V1::Accounts::Conversations::MessagesController
  raise 'UMI staff command reply guard: native message creation changed' unless controller.method_defined?(:create)
  raise 'UMI staff command reply guard: native error response changed' unless controller.private_method_defined?(:render_could_not_create_error)

  controller.prepend(Umi::Conversations::StaffCommandReplyGuard) unless controller.ancestors.include?(Umi::Conversations::StaffCommandReplyGuard)
end
