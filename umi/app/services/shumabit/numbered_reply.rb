# frozen_string_literal: true

# Creates the public reply of a claimed `reply` step, as the staff member who approved it. The text must be exactly the
# draft's reply under its approved hash, pass the reply text check and the staff command guard, fit the channel limit
# also after store links are rewritten, and the messaging window must be open at creation. The message and the step's
# `done` commit together; delivery is enqueued only after commit, so a refusal creates and sends nothing.
class Umi::Shumabit::NumberedReply
  WINDOW_HOURS = 24

  def initialize(conversation, selection)
    @conversation = conversation
    @selection = selection
  end

  def perform(option, content, sha) # rubocop:disable Metrics/CyclomaticComplexity
    @selection.with_claimed_step(option, %w[reply]) do |step|
      held!(:digest_mismatch) unless content == step.reply && sha == step.sha256 && Umi::Shumabit::SelectionOptions.sha256(content) == sha
      # Selection locks a separate instance. Refresh the request's copy under that lock before checking the inbox and status.
      @conversation.reload
      limit = Umi::ShumabitReply::Loader::CHANNEL_LIMITS[Umi::ShumabitReply::Loader.channel_profile(@conversation.inbox)]
      rule = Umi::ShumabitReply::Evidence.text_check(content, limit)
      held!(rule == 'too_long' ? :too_long : :text_check) if rule
      held!(:text_check) if Umi::Conversations::StaffCommandReplyGuard::COMMAND.match?(content)
      held!(:window_closed) unless window_open?

      create!(step, content, sha, limit)
    end
  end

  private

  def create!(step, content, sha, limit)
    approval = @selection.approval
    @conversation.open! if @conversation.resolved?
    message = Umi::SelectionReservedAttributes.write do
      @conversation.messages.create!(account_id: @conversation.account_id, inbox_id: @conversation.inbox_id, sender: approval.sender,
                                     message_type: :outgoing, content_type: :text, private: false, content: content,
                                     content_attributes: { 'umi_shumabit_reply' => { 'version' => 1, 'source_id' => approval.id,
                                                                                     'draft_note_id' => step.draft_note_id,
                                                                                     'option' => step.option, 'approved_sha256' => sha } })
    end
    held!(:too_long) if utf16_length(message.content.to_s) > limit
    record_persisted_digest(message)
    @selection.complete!(step.option, 'message_ids' => [message.id])
    message
  end

  # Differs from the approved digest exactly when store links were rewritten.
  def record_persisted_digest(message)
    digest = Umi::Shumabit::SelectionOptions.sha256(message.content.to_s)
    marker = message.content_attributes['umi_shumabit_reply'].merge('persisted_sha256' => digest)
    message.update_columns(content_attributes: message.content_attributes.merge('umi_shumabit_reply' => marker)) # rubocop:disable Rails/SkipsModelValidations
  end

  # Messenger, Instagram and WhatsApp also need a customer message within the standard 24 hours.
  def window_open?
    return false unless @conversation.can_reply?
    return true unless standard_window_channel?

    last = @conversation.messages.incoming.reorder(created_at: :desc).first
    last.present? && last.created_at > WINDOW_HOURS.hours.ago
  end

  def standard_window_channel?
    channel = @conversation.inbox.channel
    channel.is_a?(Channel::FacebookPage) || channel.is_a?(Channel::Instagram) || channel.is_a?(Channel::Whatsapp) ||
      (channel.is_a?(Channel::TwilioSms) && channel.medium == 'whatsapp')
  end

  def utf16_length(text)
    text.encode('UTF-16LE').bytesize / 2
  end

  def held!(reason)
    Umi::Shumabit::Selection.held!(reason)
  end
end
