# frozen_string_literal: true

# Raised when the bridge user would build a public message while the bridge public send guard is on.
class Umi::Conversations::BridgePublicSendRefused < StandardError
  def initialize(message = 'The bridge user cannot send public messages.')
    super
  end
end
