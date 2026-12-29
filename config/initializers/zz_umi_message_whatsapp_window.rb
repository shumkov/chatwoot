# frozen_string_literal: true

Rails.application.reloader.to_prepare do
  messages = Api::V1::Accounts::Conversations::MessagesController
  presenter = Conversations::EventDataPresenter
  unless messages.public_instance_methods(false).include?(:create) && presenter.method_defined?(:push_data)
    raise 'UMI WhatsApp reply window: message creation or conversation presenter changed'
  end

  window = Umi::Conversations::WhatsappReplyWindow
  messages.prepend(window::Messages) unless messages < window::Messages
  presenter.prepend(window::Presenter) unless presenter < window::Presenter
end
