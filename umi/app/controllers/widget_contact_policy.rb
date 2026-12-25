# frozen_string_literal: true

module Umi::WidgetContactPolicy
  module Contacts
    def update
      signed_identifier? ? super : save_entry_source
    end

    def set_user
      signed_identifier? ? super : save_entry_source
    end

    def destroy_custom_attributes
      render json: { id: @contact.id }
    end

    private

    def signed_identifier?
      permitted_params[:identifier].present? && valid_hmac?
    end

    def save_entry_source
      source = permitted_params.dig(:custom_attributes, :entry_source)
      return unless source.is_a?(String) && source.match?(/\A[[:alnum:] _.-]{1,64}\z/) && source.present?

      # Merge against the current row without running profile synchronization callbacks.
      sql = "custom_attributes = COALESCE(custom_attributes, '{}') || ?::jsonb"
      Contact.where(id: @contact.id).update_all([sql, { entry_source: source }.to_json]) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  module Conversations
    def process_update_contact
      # Keep a staff merge from removing the session contact during conversation creation.
      @contact.lock!
    end

    def transcript
      head :forbidden
    end
  end

  module Messages
    def update
      return super unless @message.content_type == 'input_email'

      @message.update!(submitted_email: contact_email)
    end
  end

  module Meetings
    private

    def set_message
      @message = Message.chat.where(conversation_id: conversations.select(:id)).find(permitted_params[:message_id])
      @conversation = @message.conversation
    end
  end
end
