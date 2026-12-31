# frozen_string_literal: true

class Umi::ExternalEchoSequence
  WINDOW = 15.seconds

  def self.candidate?(message)
    message.outgoing? && !message.private? && message.sender_id.nil? && message.content_attributes['external_echo'] == true
  end

  def self.human_responses(messages)
    sequence = new
    messages.to_h { |message| [message.id, sequence.observe(message)] }
  end

  def self.before(message)
    sequence = new
    return sequence unless message.persisted?

    # A qualifying inbound must be in this window. Replaying in order lets successive echoes share it.
    history = Message.where(conversation_id: message.conversation_id, private: false, message_type: [:incoming, :outgoing],
                            created_at: (message.created_at - WINDOW)..message.created_at)
                     .where('(created_at, id) < (?, ?)', message.created_at, message.id)
                     .reorder(:created_at, :id).preload(:sender, :inbox)
    history.each { |previous| sequence.observe(previous) }
    sequence
  end

  def automatic?(message)
    @incoming_at.present? && message.created_at <= @incoming_at + WINDOW
  end

  def observe(message)
    human = message.send(:human_response?, echo_sequence: self)
    record(message, human) unless message.private?
    human
  end

  private

  def record(message, human)
    # An unsent inbound can still have triggered an echo.
    if message.incoming? && !message.auto_reply_email?
      @incoming_at = message.created_at
    elsif human && !message.failed? && !message.content_attributes['deleted'] && !message.send(:bot_response?)
      @incoming_at = nil
    end
  end
end
