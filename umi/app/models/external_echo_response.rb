# frozen_string_literal: true

module Umi::ExternalEchoResponse
  private

  def human_response?(echo_sequence: nil, include_automatic_echoes: false)
    return false unless super()
    return true if include_automatic_echoes
    return false if content_attributes['auto_reply'] == true
    return true unless Umi::ExternalEchoSequence.candidate?(self)

    !(echo_sequence || Umi::ExternalEchoSequence.before(self)).automatic?(self)
  end
end
