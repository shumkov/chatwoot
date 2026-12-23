# frozen_string_literal: true

module Umi::Shumabit::AskSendPolicy
  SUPPORTED = %w[Channel::Email Channel::FacebookPage Channel::Instagram Channel::Line Channel::TwilioSms Channel::WebWidget Channel::Whatsapp].freeze
  OPEN_WINDOWS = %w[standard_open unrestricted].freeze
  CONFIG_READ_ONLY = :umi_ask_send_read_only_config

  # Reading the native Meta window normally fills Redis and can migrate ENV into InstallationConfig.
  module ReadOnlyConfig
    def load(config_key, default_value)
      return super unless ActiveSupport::IsolatedExecutionState[CONFIG_READ_ONLY]

      value = GlobalConfig.get(config_key)[config_key]
      return value if value.present?

      fallback = ENV.fetch(config_key, default_value).presence
      row = InstallationConfig.find_by(name: config_key) if fallback
      fallback && (row ? row.value : fallback)
    end
  end

  module ReadOnlyCache
    private

    def load_from_cache(config_key)
      return super unless ActiveSupport::IsolatedExecutionState[CONFIG_READ_ONLY]

      db_fallback(config_key)
    end
  end

  module_function

  def inbox_enabled?(inbox_id)
    Umi::Shumabit::SelectionConfiguration.ids('UMI_SHUMABIT_ASK_SEND_INBOX_IDS').to_a.include?(inbox_id)
  end

  def sends_enabled?
    Umi::Shumabit::SelectionConfiguration.guard? && Umi::Shumabit::SelectionConfiguration.ids('UMI_SHUMABIT_ASK_SEND_INBOX_IDS').present?
  end

  def text_refusal(body, inbox)
    return 'text_check' unless body.is_a?(String)
    return 'store_url' if body.include?('http://') || Umi::Shopify::MessageOrderLinkable::STORE_URL.match?(body)
    return 'text_check' if body.match?(/[\x00-\x08\x0B-\x1F\x7F]|\{[{%]/) || Umi::Conversations::StaffCommandReplyGuard::COMMAND.match?(body)

    loader = Umi::ShumabitReply::Loader
    profile = inbox.channel_type == 'Channel::Instagram' ? 'Channel::FacebookPage' : loader.channel_profile(inbox)
    Umi::ShumabitReply::Evidence.text_check(body, loader::CHANNEL_LIMITS[profile])
  end

  def outbound_body(body, inbox)
    return body if inbox.email? || inbox.web_widget?

    Messages::MarkdownRendererService.new(body, inbox.channel_type, inbox.channel).render
  end

  def exact_body?(body, inbox, outbound)
    return false unless body == outbound
    return true unless inbox.facebook? || inbox.whatsapp? || inbox.twilio_whatsapp? || inbox.web_widget?

    # These clients interpret Markdown delimiters even when the supplied text is unchanged.
    return false if body.match?(/~[^~\n]+~/)

    Messages::MarkdownRendererService.new(body, 'Channel::Sms').render == body
  end

  def destination(inbox, contact, conversation)
    case inbox.channel_type
    when 'Channel::Email' then contact.email
    when 'Channel::FacebookPage', 'Channel::Instagram' then contact.contact_inboxes.find_by(inbox_id: inbox.id)&.source_id
    else conversation.contact_inbox.source_id
    end
  end

  def transport(conversation)
    type = conversation.inbox.channel_type
    return type unless type == 'Channel::FacebookPage' && conversation.additional_attributes['type'] == 'instagram_direct_message'

    'Channel::FacebookPage/instagram_direct_message'
  end

  def window_open?(conversation)
    read_only_config do
      window = Umi::Funnel::MessageWindow.new(conversation: conversation, as_of: Time.current).perform
      window.fetch(:can_reply) && OPEN_WINDOWS.include?(window.fetch(:state)) && conversation.can_reply?
    end
  end

  def read_only_config
    previous = ActiveSupport::IsolatedExecutionState[CONFIG_READ_ONLY]
    ActiveSupport::IsolatedExecutionState[CONFIG_READ_ONLY] = true
    yield
  ensure
    ActiveSupport::IsolatedExecutionState[CONFIG_READ_ONLY] = previous
  end
end
