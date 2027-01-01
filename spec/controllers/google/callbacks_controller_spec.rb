require 'rails_helper'

RSpec.describe 'Google::CallbacksController', type: :request do
  let(:account) { create(:account) }
  let(:code) { SecureRandom.hex(10) }
  let(:email) { Faker::Internet.email }
  let(:state) { account.to_sgid(expires_in: 15.minutes).to_s }

  describe 'GET /google/callback' do
    let(:response_body_success) do
      { id_token: JWT.encode({ email: email, name: 'test' }, nil, 'none'), access_token: SecureRandom.hex(10), token_type: 'Bearer',
        refresh_token: SecureRandom.hex(10) }
    end

    let(:response_body_success_without_name) do
      { id_token: JWT.encode({ email: email }, nil, 'none'), access_token: SecureRandom.hex(10), token_type: 'Bearer',
        refresh_token: SecureRandom.hex(10) }
    end

    it 'creates inboxes if authentication is successful' do
      stub_request(:post, 'https://accounts.google.com/o/oauth2/token')
        .with(body: { 'code' => code, 'grant_type' => 'authorization_code',
                      'redirect_uri' => "#{ENV.fetch('FRONTEND_URL', 'http://localhost:3000')}/google/callback" })
        .to_return(status: 200, body: response_body_success.to_json, headers: { 'Content-Type' => 'application/json' })

      get google_callback_url, params: { code: code, state: state }

      expect(response).to redirect_to app_email_inbox_agents_url(account_id: account.id, inbox_id: account.inboxes.last.id)
      expect(account.inboxes.count).to be 1
      inbox = account.inboxes.last
      expect(inbox.name).to eq 'test'
      expect(inbox.channel.reload.provider_config.keys).to include('access_token', 'refresh_token', 'expires_on')
      expect(inbox.channel.reload.provider_config['access_token']).to eq response_body_success[:access_token]
      expect(inbox.channel.imap_address).to eq 'imap.gmail.com'
    end

    it 'updates inbox channel config if inbox exists with imap_login and authentication is successful' do
      channel_email = create(:channel_email, account: account, imap_login: email)
      inbox = channel_email.inbox
      expect(inbox.channel.provider_config).to eq({})

      stub_request(:post, 'https://accounts.google.com/o/oauth2/token')
        .with(body: { 'code' => code, 'grant_type' => 'authorization_code',
                      'redirect_uri' => "#{ENV.fetch('FRONTEND_URL', 'http://localhost:3000')}/google/callback" })
        .to_return(status: 200, body: response_body_success.to_json, headers: { 'Content-Type' => 'application/json' })

      get google_callback_url, params: { code: code, state: state }

      expect(response).to redirect_to app_email_inbox_settings_url(account_id: account.id, inbox_id: inbox.id)
      expect(account.inboxes.count).to be 1
      expect(inbox.channel.reload.provider_config.keys).to include('access_token', 'refresh_token', 'expires_on')
      expect(inbox.channel.reload.provider_config['access_token']).to eq response_body_success[:access_token]
      expect(inbox.channel.imap_address).to eq 'imap.gmail.com'
    end

    it 'creates inboxes with fallback_name when account name is not present in id_token' do
      stub_request(:post, 'https://accounts.google.com/o/oauth2/token')
        .with(body: { 'code' => code, 'grant_type' => 'authorization_code',
                      'redirect_uri' => "#{ENV.fetch('FRONTEND_URL', 'http://localhost:3000')}/google/callback" })
        .to_return(status: 200, body: response_body_success_without_name.to_json, headers: { 'Content-Type' => 'application/json' })

      get google_callback_url, params: { code: code, state: state }

      expect(response).to redirect_to app_email_inbox_agents_url(account_id: account.id, inbox_id: account.inboxes.last.id)
      expect(account.inboxes.count).to be 1
      inbox = account.inboxes.last
      expect(inbox.name).to eq email.split('@').first.parameterize.titleize
    end

    it 'redirects to google app in case of error' do
      stub_request(:post, 'https://accounts.google.com/o/oauth2/token')
        .with(body: { 'code' => code, 'grant_type' => 'authorization_code',
                      'redirect_uri' => "#{ENV.fetch('FRONTEND_URL', 'http://localhost:3000')}/google/callback" })
        .to_return(status: 401)

      get google_callback_url, params: { code: code, state: state }

      expect(response).to redirect_to '/'
    end

    context 'with a Google authorization from settings' do
      let(:administrator) { create(:user, account: account, role: :administrator) }
      let(:email) { 'shared-reader@example.com' }
      let(:old_config) { { 'access_token' => SecureRandom.hex, 'refresh_token' => SecureRandom.hex, 'expires_on' => 1.hour.ago.utc.to_s } }

      def start_google_authorization(**params)
        post "/api/v1/accounts/#{account.id}/google/authorization",
             params: params, headers: administrator.create_new_auth_token, as: :json

        CGI.parse(URI.parse(response.parsed_body.fetch('url')).query).fetch('state').first
      end

      def finish_google_authorization(signed_state, login: email)
        tokens = {
          id_token: JWT.encode({ email: login, name: 'Example Reader' }, nil, 'none'),
          access_token: SecureRandom.hex, refresh_token: SecureRandom.hex, token_type: 'Bearer'
        }
        stub_request(:post, 'https://accounts.google.com/o/oauth2/token')
          .with(body: { 'code' => code, 'grant_type' => 'authorization_code',
                        'redirect_uri' => "#{ENV.fetch('FRONTEND_URL', 'http://localhost:3000')}/google/callback" })
          .to_return(status: 200, body: tokens.to_json, headers: { 'Content-Type' => 'application/json' })
        get google_callback_url, params: { code: code, state: signed_state }
        tokens
      end

      def create_google_channel(folder: 'FirstLabel', **attributes)
        create(:channel_email, :imap_email, account: account, provider: 'google', imap_login: email,
                                            provider_config: old_config.merge('imap_folder' => folder), **attributes)
      end

      def mark_disconnected(channel)
        channel.authorization_error!
        channel.prompt_reauthorization!
      end

      %w[first second].each do |position|
        it "updates only the #{position} inbox when the login is shared" do
          first = create_google_channel
          second = create_google_channel(folder: 'SecondLabel')
          target, sibling = position == 'first' ? [first, second] : [second, first]
          folder = target.provider_config.fetch('imap_folder')
          [target, sibling].each { |channel| mark_disconnected(channel) }

          signed_state = start_google_authorization(inbox_id: target.inbox.id)
          sibling_attributes = sibling.reload.attributes
          tokens = finish_google_authorization(signed_state)

          expect(response).to redirect_to app_email_inbox_settings_url(account_id: account.id, inbox_id: target.inbox.id)
          expect(target.reload.provider_config).to include(
            'access_token' => tokens.fetch(:access_token), 'refresh_token' => tokens.fetch(:refresh_token), 'imap_folder' => folder
          )
          expect(target.provider_config['expires_on']).not_to eq(old_config['expires_on'])
          expect([target.reauthorization_required?, target.authorization_error_count]).to eq([false, 0])
          expect(sibling.reload.attributes).to eq(sibling_attributes)
          expect([sibling.reauthorization_required?, sibling.authorization_error_count]).to eq([true, 1])
          expect(account.inboxes.count).to eq(2)
        end
      end

      it 'preserves the folder and other config from an authorization without an inbox ID' do
        channel = create_google_channel(provider_config: old_config.merge('imap_folder' => 'FirstLabel', 'extra' => 'keep'))
        signed_state = start_google_authorization
        tokens = finish_google_authorization(signed_state)

        expect(response).to redirect_to app_email_inbox_settings_url(account_id: account.id, inbox_id: channel.inbox.id)
        expect(channel.reload.provider_config).to include(
          'imap_folder' => 'FirstLabel', 'extra' => 'keep', 'access_token' => tokens.fetch(:access_token)
        )
      end

      it 'refuses a different Google login without changing or creating an inbox' do
        channel = create_google_channel
        signed_state = start_google_authorization(inbox_id: channel.inbox.id)

        expect { finish_google_authorization(signed_state, login: 'other-reader@example.com') }
          .not_to(change { [channel.reload.attributes, account.inboxes.count] })
        expect(response).to redirect_to('/')
      end

      it 'refuses an inbox whose provider changed after authorization started' do
        channel = create_google_channel
        signed_state = start_google_authorization(inbox_id: channel.inbox.id)
        channel.update!(provider: 'microsoft')

        expect { finish_google_authorization(signed_state) }.not_to(change { [channel.reload.attributes, account.inboxes.count] })
        expect(response).to redirect_to('/')
      end

      it 'refuses a deleted inbox without creating a replacement' do
        channel = create_google_channel
        signed_state = start_google_authorization(inbox_id: channel.inbox.id)
        channel.inbox.destroy!

        expect { finish_google_authorization(signed_state) }.not_to(change { [account.inboxes.count, Channel::Email.where(account: account).count] })
        expect(response).to redirect_to('/')
      end

      it 'matches a Google login case-insensitively' do
        channel = create_google_channel
        signed_state = start_google_authorization(inbox_id: channel.inbox.id)
        tokens = finish_google_authorization(signed_state, login: email.upcase)

        expect(response).to redirect_to app_email_inbox_settings_url(account_id: account.id, inbox_id: channel.inbox.id)
        expect(channel.reload.provider_config['access_token']).to eq(tokens.fetch(:access_token))
        expect(account.inboxes.count).to eq(1)
      end

      it 'refuses an expired state without changing or creating an inbox' do
        channel = create_google_channel
        signed_state = start_google_authorization(inbox_id: channel.inbox.id)

        travel(16.minutes) do
          expect { finish_google_authorization(signed_state) }.not_to(change { [channel.reload.attributes, account.inboxes.count] })
          expect(response).to redirect_to('/')
        end
      end

      it 'reconnects a providerless Gmail inbox with a distinct public email' do
        channel = create_google_channel(provider: nil, email: 'public-inbox@example.com')
        signed_state = start_google_authorization(inbox_id: channel.inbox.id)
        tokens = finish_google_authorization(signed_state)

        expect(response).to redirect_to app_email_inbox_settings_url(account_id: account.id, inbox_id: channel.inbox.id)
        expect(channel.reload).to be_google
        expect(channel.provider_config['access_token']).to eq(tokens.fetch(:access_token))
      end

      it 'reconnects a channel with a null provider config' do
        channel = create_google_channel(provider_config: nil)
        signed_state = start_google_authorization(inbox_id: channel.inbox.id)
        tokens = finish_google_authorization(signed_state)

        expect(response).to redirect_to app_email_inbox_settings_url(account_id: account.id, inbox_id: channel.inbox.id)
        expect(channel.reload.provider_config['access_token']).to eq(tokens.fetch(:access_token))
      end
    end
  end
end
