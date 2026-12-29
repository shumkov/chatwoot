# frozen_string_literal: true

module Umi::Conversations::WhatsappReplyWindow
  module Messages
    def create
      if @conversation.inbox.whatsapp? && whatsapp_session_reply? && !@conversation.can_reply?
        return render_could_not_create_error(I18n.t('errors.whatsapp.reply_window_closed'))
      end

      super
    end

    private

    def whatsapp_session_reply?
      Message.type_for_attribute('message_type').cast(params[:message_type] || 'outgoing') == 'outgoing' &&
        !ActiveModel::Type::Boolean.new.cast(params[:private]) &&
        params[:template_params].blank? &&
        params[:source_id].blank? &&
        Message.type_for_attribute('content_type').cast(params[:content_type]) != 'voice_call'
    end
  end

  module Presenter
    def push_data
      data = super
      data[:whatsapp_last_incoming_at] = last_incoming_message&.created_at&.to_i if inbox.whatsapp?
      data
    end
  end
end
