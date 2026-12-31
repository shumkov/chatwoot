# frozen_string_literal: true

class Umi::CustomerAcknowledgement # rubocop:disable Metrics/ClassLength
  CONFIG_NAME = 'UMI_CUSTOMER_ACKNOWLEDGEMENTS'
  MARKER = 'umi_customer_acknowledgement'
  BOUNDARY = 'umi_acknowledgement_closed_message_id'
  DAY_COPY = "ขออภัยที่ทำให้คุณต้องรอนะคะ เราได้รับข้อความแล้วและจะรีบตอบกลับโดยเร็วที่สุดค่ะ\n\n" \
             'Sorry to keep you waiting. We’ve received your message and will reply as soon as possible.'
  NIGHT_COPY = 'ขอบคุณที่ติดต่อ UMI ค่ะ ทีมงานให้บริการทุกวัน 09:00–21:00 น. (เวลาประเทศไทย) ' \
               "เราจะกลับมาตอบข้อความตั้งแต่เวลา 09:00 น. ค่ะ\n\n" \
               'Thank you for contacting UMI. Our team is available daily, 09:00–21:00 Bangkok time. ' \
               'We’ll be back to reply from 09:00.'
  COLLABORATION_SEGMENT = 'collaboration_request'
  COLLABORATION_COPY = {
    'en' => 'Thank you for reaching out. We have passed your message to our team, and they will get back to you if there is a fit.',
    'ru' => 'Спасибо за обращение. Мы передали ваше предложение команде — если будет подходящий формат, с вами свяжутся.',
    'th' => 'ขอบคุณที่ติดต่อมานะคะ ทางเราได้ส่งต่อข้อความของคุณให้ทีมงานเรียบร้อยแล้ว หากมีโอกาสที่เหมาะสม ทีมงานจะติดต่อกลับค่ะ'
  }.freeze
  HUMAN_AGENT_FLAGS = {
    'Channel::FacebookPage' => 'ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT',
    'Channel::Instagram' => 'ENABLE_INSTAGRAM_CHANNEL_HUMAN_AGENT'
  }.freeze
  # A burst whose first eligible message follows a human-direction reply in the
  # same conversation within this window continues that exchange.
  CONTINUATION_WINDOW = 12.hours
  # Any of these makes a message a possible nudge on an unanswered question.
  QUESTION_MARKS = '?？﹖¿؟‽⁇⁈⁉❓❔'
  # Text that carries no words, digits or question: punctuation, symbols, emoji
  # and the invisible characters emoji sequences are built from.
  SYMBOL_TEXT = /\A[\p{P}\p{S}\p{Extended_Pictographic}\p{Space}\p{Cf}\u{FE0E}\u{FE0F}\u{20E3}]*\z/

  def self.configuration
    InstallationConfig.find_by(name: CONFIG_NAME)&.value
  end

  def self.schedule(message)
    settings = configuration
    return unless settings&.fetch('inbox_ids')&.include?(message.inbox_id)

    new(message, settings).schedule
  end

  def self.acknowledge_collaboration(message)
    settings = configuration&.dig('segments', COLLABORATION_SEGMENT)
    return unless settings&.fetch('inbox_ids')&.include?(message.inbox_id)

    new(message, settings).perform_collaboration
  end

  def self.generation_for(settings, inbox_id)
    settings.fetch('inbox_started_at', {}).fetch(inbox_id.to_s, settings.fetch('started_at'))
  end

  def initialize(message, settings)
    @message = message
    @conversation = message.conversation
    @inbox = message.inbox
    @generation = self.class.generation_for(settings, @inbox.id)
    @started_at = Time.iso8601(@generation)
  end

  def schedule
    return unless eligible?(@message) && @message.created_at >= @started_at

    validate_configuration!
    mode = working_at?(@message.created_at) ? 'day' : 'night'
    due_at = mode == 'day' ? @message.created_at + 5.minutes : Time.current
    Umi::CustomerAcknowledgementJob.set(wait_until: due_at).perform_later(@message.id, @generation, mode)
  end

  def perform(mode)
    validate_configuration!
    @conversation.with_lock { acknowledge(mode) }
  end

  def perform_collaboration
    @conversation.with_lock do
      @message.reload
      next unless collaboration_eligible?

      messages = @conversation.messages.reorder(:created_at, :id).to_a
      next unless collaboration_history_clear?(messages)

      sender = User.find_by(id: Umi::ShumabitReply::Configuration.bridge_user_id)
      next unless sender

      locale = collaboration_locale(messages)
      marker = { segment: COLLABORATION_SEGMENT, locale: locale, source_message_id: @message.id }
      @conversation.messages.create!(account_id: @conversation.account_id, inbox_id: @inbox.id, sender: sender,
                                     message_type: :template, content: COLLABORATION_COPY.fetch(locale), content_attributes: { MARKER => marker })
    end
  end

  private

  def collaboration_eligible? # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    return false unless @conversation.open? && @conversation.created_at >= @started_at
    return false if @conversation.contact.additional_attributes['umi_profile_redacted']
    return false unless @conversation.custom_attributes['umi_sales_status'] == 'not_sales'
    return false unless @message.created_at >= @started_at && @message.created_at > 24.hours.ago && eligible?(@message)

    collaboration_labels? && collaboration_channel? && !human_agent_tag? && @conversation.can_reply?
  end

  def collaboration_labels?
    labels = @conversation.label_list
    labels.include?(COLLABORATION_SEGMENT) && !labels.intersect?(%w[spam collaboration-pending recruitment]) &&
      labels.none? { |label| label.start_with?('intent-', 'support-') }
  end

  def collaboration_channel?
    %w[Channel::FacebookPage Channel::Instagram Channel::WebWidget Channel::Line Channel::Whatsapp].include?(@inbox.channel_type) ||
      (@inbox.channel_type == 'Channel::TwilioSms' && @inbox.channel.whatsapp?)
  end

  def collaboration_history_clear?(messages)
    first = messages.find { |item| live_collaboration_incoming?(item) }
    first && first.created_at >= @started_at && messages.none? { |item| collaboration_blocker?(item) }
  end

  def live_collaboration_incoming?(message)
    message.incoming? && !message.private? && !message.content_attributes['umi_recovered']
  end

  def collaboration_blocker?(message)
    return true if message.content_attributes[MARKER]
    return message.outgoing? || message.template? unless message.private?

    draft = message.content_attributes['shumabit_draft']
    flag = draft['safety_flag'] if draft.is_a?(Hash)
    flag.present? && flag != 'none'
  end

  def collaboration_locale(messages)
    earlier = messages.reverse_each.select do |item|
      item.id < @message.id && live_collaboration_incoming?(item) && !item.content_attributes['deleted']
    end
    ([@message] + earlier).each do |item|
      text = item.content.to_s
      return 'th' if text.match?(/\p{Thai}/)
      return 'ru' if text.match?(/\p{Cyrillic}/)
    end

    'en'
  end

  def human_agent_tag?
    flag = HUMAN_AGENT_FLAGS[@inbox.channel_type]
    flag && GlobalConfigService.load(flag, nil)
  end

  def acknowledge(mode) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    @message.reload
    return unless @conversation.open? && eligible?(@message) && @message.created_at >= @started_at
    return if @message.created_at < 24.hours.ago || @conversation.label_list.include?('spam')
    return unless working_at?(Time.current) == (mode == 'day')

    messages = current_messages
    return unless messages.any? { |item| item.id == @message.id }
    return if messages.any? { |item| item.content_attributes[MARKER] }

    first = messages.find { |item| eligible?(item) }
    return unless first
    return if mode == 'day' && first.created_at > 5.minutes.ago
    return if mode == 'night' && recent_human_reply?
    return if continuation?(first) || symbols_only?(messages)

    @conversation.messages.create!(account_id: @conversation.account_id, inbox_id: @inbox.id,
                                   message_type: :template, content: mode == 'day' ? DAY_COPY : NIGHT_COPY,
                                   content_attributes: { MARKER => { mode: mode, first_message_id: first.id } })
  end

  # Judged from the burst's first eligible message, not from execution time, so
  # a burst that starts as a continuation stays one however late its jobs run.
  # The whole conversation counts: the resolve/snooze boundary and the
  # activation time bound the burst, not this history.
  def continuation?(first)
    @conversation.messages.where(message_type: :outgoing, private: false,
                                 created_at: (first.created_at - CONTINUATION_WINDOW)..first.created_at)
                 .includes(:sender).any? { |item| acknowledgement_blocker?(item) }
  end

  # Every public incoming row of the burst counts, including events that
  # cannot trigger an acknowledgement themselves (recovered rows, pure story
  # events), so their content and media are judged too. Deleted and
  # unsupported rows carry content nobody can read, so they block the veto.
  def symbols_only?(messages) # rubocop:disable Metrics/CyclomaticComplexity
    inputs = messages.select { |item| item.incoming? && !item.private? && !item.auto_reply_email? }
    inputs.none? { |item| item.content_attributes['deleted'] || item.content_attributes['is_unsupported'] } &&
      inputs.all? { |item| symbol_only?(item) }
  end

  # Only a story reply's own story attachment is context; any other attachment,
  # stickers included (they arrive as images), is substantive.
  def symbol_only?(message) # rubocop:disable Metrics/CyclomaticComplexity
    story_reply = message.content_attributes['image_type'] == 'ig_story_reply'
    return false unless message.attachments.all? { |attachment| story_reply && attachment.file_type == 'ig_story' }
    # Blank text without even a story attachment is content Chatwoot failed to
    # read (for example a media download that failed), not symbols.
    return false if message.content.blank? && message.attachments.empty?

    text = message.content.to_s
    !text.match?(/[\p{L}\p{N}]/) && text.count(QUESTION_MARKS).zero? && text.match?(SYMBOL_TEXT)
  end

  def recent_human_reply?
    @conversation.messages.where(created_at: 5.minutes.ago..).includes(:sender).any? { |item| acknowledgement_blocker?(item) }
  end

  # A provider's automatic answer still suppresses a second automatic acknowledgement.
  def acknowledgement_blocker?(item)
    !item.private? && !item.failed? && !item.content_attributes['deleted'] &&
      !item.content_attributes['umi_recovered'] && item.send(:human_response?, include_automatic_echoes: true) && !item.send(:bot_response?)
  end

  def eligible?(message) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    message.incoming? && !message.private? && !message.auto_reply_email? &&
      !message.content_attributes['deleted'] && !message.content_attributes['umi_recovered'] &&
      !message.content_attributes['is_unsupported'] && (message.content.present? || message.attachments.any?) &&
      %w[story_mention ig_story ig_post].exclude?(message.content_attributes['image_type']) &&
      (message.content_attributes['image_type'] == 'ig_story_reply' ||
        message.attachments.none? { |attachment| %w[story_mention share ig_post ig_reel ig_story].include?(attachment.file_type) })
  end

  def current_messages
    boundary = @conversation.additional_attributes.fetch(BOUNDARY, 0)
    messages = @conversation.messages.where('id > ?', boundary).where(created_at: @started_at..)
                            .includes(:sender, :attachments, :inbox).order(:created_at, :id).to_a
    last_human = messages.reverse.find { |item| acknowledgement_blocker?(item) }
    return messages unless last_human

    messages.drop(messages.index(last_human) + 1)
  end

  def working_at?(time)
    local = time.in_time_zone(@inbox.timezone)
    hours = @inbox.working_hours.find_by!(day_of_week: local.wday)
    return false if hours.closed_all_day?
    return true if hours.open_all_day?

    minutes = (local.hour * 60) + local.min
    minutes >= (hours.open_hour * 60) + hours.open_minutes && minutes < (hours.close_hour * 60) + hours.close_minutes
  end

  def validate_configuration! # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    @inbox.reload
    supported_channel = %w[Channel::FacebookPage Channel::WebWidget Channel::Line].include?(@inbox.channel_type) ||
                        (@inbox.channel_type == 'Channel::TwilioSms' && @inbox.channel.whatsapp?)
    unless supported_channel && @inbox.working_hours_enabled? &&
           @inbox.out_of_office_message.blank? && !@inbox.greeting_enabled?
      raise ArgumentError, 'Customer acknowledgements require a supported inbox with business hours and native auto-replies disabled'
    end
    raise ArgumentError, 'Customer acknowledgement copy requires Asia/Bangkok hours' unless @inbox.timezone == 'Asia/Bangkok'

    unless @inbox.working_hours.count == 7 && @inbox.working_hours.all? do |hours|
      !hours.closed_all_day? && !hours.open_all_day? &&
      [hours.open_hour, hours.open_minutes, hours.close_hour, hours.close_minutes] == [9, 0, 21, 0]
    end
      raise ArgumentError, 'Customer acknowledgement copy requires daily 09:00–21:00 hours'
    end
    return unless human_agent_tag?

    raise ArgumentError, 'Automated acknowledgements cannot use the global HUMAN_AGENT messaging tag'
  end
end
