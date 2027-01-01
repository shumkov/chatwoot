# frozen_string_literal: true

module Umi::GoogleReconnectState
  PURPOSE = 'umi_google_reconnect'

  def self.eligible?(inbox)
    channel = inbox.channel
    channel.is_a?(::Channel::Email) && channel.account_id == inbox.account_id &&
      (channel.google? || (channel.provider.blank? && channel.legacy_google?))
  end

  private

  def state
    return super unless params.key?(:inbox_id)

    # Validate the scalar ID before find can coerce a partial number or accept an array.
    raise ActiveRecord::RecordNotFound unless params[:inbox_id].to_s.match?(/\A[1-9]\d*\z/)

    inbox = Current.account.inboxes.find(params[:inbox_id])
    raise ActiveRecord::RecordNotFound unless Umi::GoogleReconnectState.eligible?(inbox)

    inbox.to_sgid(expires_in: 15.minutes, for: PURPOSE).to_s
  end
end
