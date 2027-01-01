require 'rails_helper'

RSpec.describe 'Google reconnect auditing', type: :request do
  it 'writes one inbox update audit with the folder present before and after reconnect' do
    account = create(:account)
    administrator = create(:user, account: account, role: :administrator)
    login = 'reader@example.com'
    provider_config = { imap_folder: 'TestLabel', access_token: SecureRandom.hex, refresh_token: SecureRandom.hex }
    channel = create(:channel_email, :imap_email, account: account, provider: 'google', imap_login: login, provider_config: provider_config)
    inbox = channel.inbox
    audits = Enterprise::AuditLog.where(auditable_type: 'Inbox', auditable_id: inbox.id, action: 'update')

    post "/api/v1/accounts/#{account.id}/google/authorization", params: { inbox_id: inbox.id },
                                                                headers: administrator.create_new_auth_token, as: :json
    signed_state = CGI.parse(URI.parse(response.parsed_body.fetch('url')).query).fetch('state').first

    stub_request(:post, 'https://accounts.google.com/o/oauth2/token')
      .to_return(
        status: 200,
        headers: { 'Content-Type' => 'application/json' },
        body: {
          id_token: JWT.encode({ email: login }, nil, 'none'),
          access_token: SecureRandom.hex, refresh_token: SecureRandom.hex, token_type: 'Bearer'
        }.to_json
      )

    expect do
      get google_callback_url, params: { code: SecureRandom.hex, state: signed_state }
    end.to change(audits, :count).by(1)
    expect(response).to redirect_to app_email_inbox_settings_url(account_id: account.id, inbox_id: inbox.id)
    folder_changes = audits.last.audited_changes.fetch('provider_config').map { |config| config['imap_folder'] }
    expect(folder_changes).to eq(%w[TestLabel TestLabel])
  end
end
