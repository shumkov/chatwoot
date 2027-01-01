# frozen_string_literal: true

module Umi::GoogleReconnectCallback
  private

  def account_from_signed_id
    @reconnect_inbox = GlobalID::Locator.locate_signed(params[:state], for: Umi::GoogleReconnectState::PURPOSE, only: ::Inbox)
    @reconnect_inbox ? @reconnect_inbox.account : super
  end

  def find_channel_by_email
    account # resolving the state records which inbox is being reconnected
    return super unless @reconnect_inbox

    raise 'Inbox can no longer be reconnected with Google' unless Umi::GoogleReconnectState.eligible?(@reconnect_inbox)

    channel = @reconnect_inbox.channel
    login = channel.imap_login.presence || channel.email
    raise 'Google login does not match the inbox being reconnected' unless login.casecmp?(users_data['email'])

    channel
  end

  # Merge the native token-only assignment in the record's writer so the callback saves once.
  def update_channel(channel_email)
    previous = channel_email.provider_config || {}
    channel_email.define_singleton_method(:provider_config=) { |tokens| super(previous.merge(tokens.stringify_keys)) }
    super
  end
end
