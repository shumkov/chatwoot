# frozen_string_literal: true

# UMI patch: staff commerce commands (/send-product, /draft-order, /payment-qr) run only from a private note. Reply is
# the default tab in the mobile app, so a command typed there would otherwise reach the customer as text. A public
# message of any sending type (outgoing or template, by name or number) whose content, after leading Unicode or
# zero-width space and in any letter case, starts with one of them is refused before the native action creates or
# sends anything. A reply that only mentions a command elsewhere in its text is unaffected.
module Umi::Conversations::StaffCommandReplyGuard
  COMMAND = %r{\A[[:space:]\u200B-\u200D\u2060\uFEFF]*/(?:send-product|draft-order|payment-qr)(?=[[:space:]]|\z)}i
  NOT_SENT = %w[incoming activity 0 2].freeze

  def create
    return super if ActiveModel::Type::Boolean.new.cast(params[:private])
    return super if NOT_SENT.include?(params[:message_type].to_s) || !COMMAND.match?(params[:content].to_s)

    render_could_not_create_error('Staff commands go in a private note. This reply was not sent.')
  end
end
