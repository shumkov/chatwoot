# frozen_string_literal: true

# A dedicated Chatwoot user can reply to job enquiries and leave notes anywhere.
# Matching a label never grants access to a conversation the user cannot already see.
module Umi::Conversations::HrBotPublicSendGuard
  def self.user_id
    value = ENV.fetch('UMI_HR_BOT_USER_ID', '')
    return if value.blank?

    raise ArgumentError, 'UMI_HR_BOT_USER_ID must be a positive integer' unless value.match?(/\A[1-9]\d*\z/)
    if value.to_i == Umi::Shumabit::SelectionConfiguration.bridge_user_id
      raise ArgumentError, 'UMI_HR_BOT_USER_ID must differ from UMI_COMMERCE_BRIDGE_USER_ID'
    end

    value.to_i
  end

  def self.applies?(builder_user = nil)
    id = user_id
    id && [Current.user, builder_user].any? { |user| user.is_a?(User) && user.id == id }
  end

  def self.refused?(conversation, private_flag: false, builder_user: nil)
    applies?(builder_user) && Umi::Conversations::BridgePublicSendGuard.public?(private_flag) && conversation.label_list.exclude?('recruitment')
  end

  module RecruitmentLabel
    extend ActiveSupport::Concern

    included do
      validate :prevent_hr_bot_self_grant
    end

    private

    def prevent_hr_bot_self_grant
      return unless Umi::Conversations::HrBotPublicSendGuard.applies?

      # The tagger matches names case-insensitively and reparses the comma-joined cache on reload.
      # A quoted label containing a comma can become two labels in that cache.
      cached_labels = ActsAsTaggableOn.default_parser.new(label_list).parse
      return unless (label_list | cached_labels).any? { |label| label.casecmp?('recruitment') }
      return if tags_on(:labels).exists?(name: 'recruitment')

      errors.add(:base, 'The HR bot cannot add the recruitment label.')
    end
  end

  module Builder
    def perform
      if Umi::Conversations::HrBotPublicSendGuard.refused?(@conversation, private_flag: @private, builder_user: @user)
        raise Umi::Conversations::BridgePublicSendRefused, 'The HR bot can only reply in recruitment conversations.'
      end

      super
    end
  end

  module Messages
    def create
      return head :forbidden if Umi::Conversations::HrBotPublicSendGuard.refused?(@conversation, private_flag: params[:private])

      super
    end

    def retry
      return head :forbidden if Umi::Conversations::HrBotPublicSendGuard.refused?(@conversation)

      super
    end
  end

  module Conversations
    def create
      return head :forbidden if Umi::Conversations::HrBotPublicSendGuard.applies?

      super
    end

    private

    # The native before_action can persist a contact inbox before create runs.
    def contact_inbox
      super unless Umi::Conversations::HrBotPublicSendGuard.applies?
    end
  end
end
