# frozen_string_literal: true

Rails.application.config.to_prepare do
  policy = Umi::WidgetContactPolicy
  {
    Api::V1::Widget::ContactsController => [policy::Contacts, %i[update set_user destroy_custom_attributes valid_hmac?]],
    Api::V1::Widget::ConversationsController => [policy::Conversations, %i[process_update_contact transcript]],
    Api::V1::Widget::MessagesController => [policy::Messages, %i[update]],
    Api::V1::Widget::Integrations::DyteController => [policy::Meetings, %i[set_message]]
  }.each do |controller, (extension, methods)|
    missing = methods - controller.public_instance_methods(false) - controller.private_instance_methods(false)
    raise "UMI widget contact policy: #{controller} missing #{missing.join(', ')}" if missing.any?

    controller.prepend(extension) unless controller.include?(extension)
  end
end
