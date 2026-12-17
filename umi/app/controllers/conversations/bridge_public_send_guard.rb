# frozen_string_literal: true

# UMI patch: while UMI_BRIDGE_PUBLIC_SEND_GUARD is on, the Shumabit bridge user (UMI_COMMERCE_BRIDGE_USER_ID) sends no
# public message through the native paths. Its credential is readable by the model it runs, so on its own it must not
# reach a customer; approved replies and product cards are created by the numbered-action services behind their own
# endpoints, which never use these paths.
#
# - Builder: when the request user or the builder's user is the bridge user, any message that is not a private note
#   (the private flag cast to true) raises BridgePublicSendRefused. The builder keeps the flag uncast, so it is cast here.
# - Messages create: the native action answers every error as 422, so the request is refused with 403 before the
#   native action builds anything.
# - Conversations create: the error is raised inside the native transaction, so the new conversation has rolled back
#   when the 403 is rendered.
# - Retry: every retry by the bridge user is refused with 403.
module Umi::Conversations::BridgePublicSendGuard
  def self.applies?(user = Current.user)
    Umi::Shumabit::SelectionConfiguration.guard? && Umi::Shumabit::SelectionConfiguration.bridge_user?(user)
  end

  def self.public?(value)
    ActiveModel::Type::Boolean.new.cast(value) != true
  end

  module Builder
    def perform
      guard = Umi::Conversations::BridgePublicSendGuard
      raise Umi::Conversations::BridgePublicSendRefused if (guard.applies?(@user) || guard.applies?) && guard.public?(@private)

      super
    end
  end

  module Messages
    def create
      if Umi::Conversations::BridgePublicSendGuard.applies? && Umi::Conversations::BridgePublicSendGuard.public?(params[:private])
        return head :forbidden
      end

      super
    end

    def retry
      return head :forbidden if Umi::Conversations::BridgePublicSendGuard.applies?

      super
    end
  end

  module Conversations
    def create
      super
    rescue Umi::Conversations::BridgePublicSendRefused
      head :forbidden
    end
  end
end
