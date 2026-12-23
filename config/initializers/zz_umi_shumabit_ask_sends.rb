# frozen_string_literal: true

Rails.application.config.filter_parameters += [/\A(?:body|recipient|subject)\z/]

Rails.application.routes.append do
  scope '/api/v1/accounts/:account_id/umi/shumabit/ask_sends' do
    post '/', to: 'umi/shumabit/ask_sends#create'
    get '/', to: 'umi/shumabit/ask_sends#index'
    get '/:go_ref', to: 'umi/shumabit/ask_sends#show'
    post '/:go_ref/fence', to: 'umi/shumabit/ask_sends#fence'
  end
end

Rails.application.config.to_prepare do
  transports = Umi::Shumabit::AskSendTransports
  {
    Base::SendOnChannelService => [transports::Base, :perform],
    Whatsapp::Providers::BaseService => [transports::WhatsappProvider, :process_response],
    ConversationReplyMailer => [Umi::Shumabit::AskSendMailer, :email_reply],
    Api::V1::Accounts::Conversations::MessagesController => [Umi::Shumabit::AskSendRetryGuard, :retry],
    SendReplyJob => [Umi::Shumabit::AskSendJobRouting, :perform]
  }.each do |klass, (patch, method)|
    raise "UMI Ask sends: #{klass}##{method} changed" unless klass.method_defined?(method)

    klass.prepend(patch) unless klass < patch
  end

  {
    Facebook::SendOnFacebookService => [transports::Facebook, %i[perform_reply]],
    Instagram::BaseSendService => [transports::Instagram, %i[perform_reply message_params process_response]],
    Line::SendOnLineService => [transports::Line, %i[perform_reply]],
    Whatsapp::SendOnWhatsappService => [transports::Whatsapp, %i[perform_reply]],
    Twilio::SendOnTwilioService => [transports::Twilio, %i[perform_reply]],
    Email::SendOnEmailService => [transports::Email, %i[perform_reply]]
  }.each do |klass, (patch, methods)|
    raise "UMI Ask sends: #{klass} delivery hooks changed" unless methods.all? { |method| klass.private_method_defined?(method) }

    klass.prepend(patch) unless klass < patch
  end

  Message.include(Umi::Shumabit::AskSendMessageHooks) unless Message < Umi::Shumabit::AskSendMessageHooks
  Conversation.include(Umi::Shumabit::AskSendConversationHooks) unless Conversation < Umi::Shumabit::AskSendConversationHooks
  config_reader = Umi::Shumabit::AskSendPolicy::ReadOnlyConfig
  GlobalConfigService.singleton_class.prepend(config_reader) unless GlobalConfigService.singleton_class < config_reader
  cache_reader = Umi::Shumabit::AskSendPolicy::ReadOnlyCache
  GlobalConfig.singleton_class.prepend(cache_reader) unless GlobalConfig.singleton_class < cache_reader
end
