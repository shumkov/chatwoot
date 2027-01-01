# frozen_string_literal: true

# UMI patch: fetch from a configured Gmail label and keep the inbox config during OAuth.
#
# Umi::Imap::ConfigurableFolder selects the folder named in provider_config['imap_folder'].
# Umi::Imap::PreserveProviderConfig keeps extra keys and returns the refreshed token to the poll.
# The Google reconnect prepends bind the selected inbox and preserve its config in one save.
# remove-when: upstream Chatwoot adds a per-inbox source folder/label for the email channel.

Rails.application.reloader.to_prepare do
  unless Imap::BaseFetchEmailService.private_method_defined?(:build_imap_client)
    raise 'UMI zz_umi_email_imap_folder: Imap::BaseFetchEmailService#build_imap_client no longer exists — rebase the patch.'
  end
  unless BaseRefreshOauthTokenService.method_defined?(:update_channel_provider_config)
    raise 'UMI zz_umi_email_imap_folder: BaseRefreshOauthTokenService#update_channel_provider_config no longer exists — rebase.'
  end

  {
    BaseRefreshOauthTokenService => [:refresh_tokens],
    Api::V1::Accounts::Google::AuthorizationsController => [:state],
    Google::CallbacksController => [:account, :account_from_signed_id, :find_channel_by_email, :update_channel, :users_data]
  }.each do |klass, methods|
    methods.each do |name|
      next if klass.method_defined?(name) || klass.private_method_defined?(name)

      raise "UMI zz_umi_email_imap_folder: #{klass}##{name} no longer exists. Rebase the patch."
    end
  end

  {
    Imap::BaseFetchEmailService => Umi::Imap::ConfigurableFolder,
    BaseRefreshOauthTokenService => Umi::Imap::PreserveProviderConfig,
    Api::V1::Accounts::Google::AuthorizationsController => Umi::GoogleReconnectState,
    Google::CallbacksController => Umi::GoogleReconnectCallback
  }.each { |klass, mod| klass.prepend(mod) unless klass.include?(mod) }
end
