# frozen_string_literal: true

module Umi::Shumabit::AskSendMailer
  def email_reply(message)
    delivery = params[:ask_delivery]
    row = delivery&.row || Umi::AskSend.find_by(message_id: message.id)
    return super unless row

    init_conversation_attributes(message.conversation)
    @message = message
    @options = {
      to: row.recipient, cc: nil, bcc: nil, subject: row.subject, from: email_from, reply_to: email_reply_to,
      message_id: custom_message_id, in_reply_to: in_reply_to_email, references: references_header,
      content_type: 'text/plain', body: delivery ? delivery.body : message.content
    }
    oauth_smtp_settings
    set_delivery_method
    mail(@options)
  end
end
