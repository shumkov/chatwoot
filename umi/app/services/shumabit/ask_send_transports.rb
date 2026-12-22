# frozen_string_literal: true

module Umi::Shumabit::AskSendTransports
  module Base
    def perform
      row = Umi::AskSend.find_by(message_id: message.id)
      return super unless row

      @ask_delivery = Umi::Shumabit::AskSendDelivery.new(row, message)
      claimed = @ask_delivery.claim!
      return unless claimed

      super
      @ask_delivery.record_result!(ask_provider_proof, rejection: @ask_rejection)
    rescue StandardError => e
      raise unless claimed

      @ask_delivery.unconfirmed!(e)
    end

    private

    def ask_provider_proof
      message.reload
      case @ask_delivery.row.channel_type
      when 'Channel::Email'
        { type: 'smtp_returned' } if @ask_smtp_returned
      when 'Channel::Line'
        { type: 'line_delivered' } if @ask_line_delivered && message.status.in?(%w[delivered read])
      else
        { type: 'source_id', source_id: message.source_id } if message.source_id.present?
      end
    end

    def reject_ask_delivery(reason = 'provider_rejected')
      @ask_rejection = reason
      Messages::StatusUpdateService.new(message, 'failed', reason).perform
    end
  end

  module Facebook
    private

    def perform_reply
      return super unless @ask_delivery

      payload = { recipient: { id: @ask_delivery.recipient }, message: { text: @ask_delivery.body }, messaging_type: 'RESPONSE' }
      result = JSON.parse(::Facebook::Messenger::Bot.deliver(payload, page_id: channel.page_id))
      message.update!(source_id: result['message_id']) if result['message_id'].present?
    rescue ::Facebook::Messenger::FacebookError => e
      raise unless @ask_delivery

      handle_ask_facebook_error(e)
    end

    def handle_ask_facebook_error(error)
      code = error.code.to_i
      code == 190 ? channel.authorization_error! : handle_facebook_error(error)
      raise error if code.zero? || code.in?([1, 2, 1200]) || error.is_a?(::Facebook::Messenger::Bot::InternalError)

      reject_ask_delivery
    end
  end

  module Instagram
    private

    def perform_reply
      return super unless @ask_delivery

      send_content
    end

    def message_params
      return super unless @ask_delivery

      { recipient: { id: @ask_delivery.recipient }, message: { text: @ask_delivery.body } }
    end

    def process_response(response, message_content)
      return super unless @ask_delivery

      result = response.parsed_response
      return reject_ask_delivery if Umi::Shumabit::AskSendTransports.meta_rejected?(response, result)

      message.update!(source_id: result['message_id']) if response.success? && result['error'].blank? && result['message_id'].present?
    end
  end

  module Line
    private

    def perform_reply
      return super unless @ask_delivery

      response = channel.client.push_message(@ask_delivery.recipient, { type: 'text', text: @ask_delivery.body })
      case response&.code.to_i
      when 200
        Messages::StatusUpdateService.new(message, 'delivered').perform
        @ask_line_delivered = true
      when 400..407, 409..498
        reject_ask_delivery
      end
    end
  end

  module Whatsapp
    private

    def perform_reply
      return super unless @ask_delivery

      body = @ask_delivery.body
      rejection = method(:reject_ask_delivery)
      message.define_singleton_method(:outgoing_content) { body }
      message.define_singleton_method(:umi_reject_ask_delivery) { rejection.call }
      source_id = channel.send_message(@ask_delivery.recipient, message)
      message.update!(source_id: source_id) if source_id.present?
    end
  end

  module WhatsappProvider
    def process_response(response, message)
      return super unless message.respond_to?(:umi_reject_ask_delivery)

      result = response.parsed_response
      if Umi::Shumabit::AskSendTransports.meta_rejected?(response, result)
        message.umi_reject_ask_delivery
        return
      end

      result.dig('messages', 0, 'id') if response.success? && result['error'].blank?
    end
  end

  def self.meta_rejected?(response, result)
    status = response.code.to_i
    status.in?(400..498) && status != 408 && result.dig('error', 'code').present?
  end

  module Twilio
    private

    def perform_reply
      return super unless @ask_delivery

      result = channel.send_message(to: @ask_delivery.recipient, body: @ask_delivery.body)
      message.update!(source_id: result.sid) if result
    rescue ::Twilio::REST::RestError => e
      raise unless @ask_delivery && e.status_code.in?(400..498) && e.status_code != 408

      reject_ask_delivery
    end
  end

  module Email
    private

    def perform_reply
      return super unless @ask_delivery

      mail = ConversationReplyMailer.with(account: message.account, ask_delivery: @ask_delivery).email_reply(message).message
      return reject_ask_delivery('smtp_unavailable') unless mail.delivery_method.is_a?(Mail::SMTP) && mail.perform_deliveries
      return reject_ask_delivery('mail_changed') unless approved_mail?(mail)

      mail.delivery_method.deliver!(mail)
      @ask_smtp_returned = true
      message.update!(source_id: mail.message_id)
    rescue Net::SMTPFatalError
      raise unless @ask_delivery

      reject_ask_delivery
    end

    def approved_mail?(mail)
      mail.to == [@ask_delivery.recipient] && mail.cc.blank? && mail.bcc.blank? &&
        mail.subject == @ask_delivery.row.subject && mail.mime_type == 'text/plain' &&
        Mail::Utilities.to_lf(mail.body.decoded) == @ask_delivery.body
    end
  end
end
