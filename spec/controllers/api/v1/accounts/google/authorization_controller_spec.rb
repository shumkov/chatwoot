require 'rails_helper'

RSpec.describe 'Google Authorization API', type: :request do
  let(:account) { create(:account) }

  describe 'POST /api/v1/accounts/{account.id}/google/authorization' do
    context 'when it is an unauthenticated user' do
      it 'returns unauthorized' do
        post "/api/v1/accounts/#{account.id}/google/authorization"

        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when it is an authenticated user' do
      let(:agent) { create(:user, account: account, role: :agent) }
      let(:administrator) { create(:user, account: account, role: :administrator) }

      it 'returns unathorized for agent' do
        post "/api/v1/accounts/#{account.id}/google/authorization",
             headers: agent.create_new_auth_token,
             params: { email: administrator.email },
             as: :json

        expect(response).to have_http_status(:unauthorized)
      end

      it 'creates a new authorization and returns the redirect url' do
        post "/api/v1/accounts/#{account.id}/google/authorization",
             headers: administrator.create_new_auth_token,
             params: { email: administrator.email },
             as: :json

        expect(response).to have_http_status(:success)

        # Validate URL components
        url = response.parsed_body['url']
        uri = URI.parse(url)
        params = CGI.parse(uri.query)

        expect(url).to start_with('https://accounts.google.com/o/oauth2/auth')
        expect(params['scope']).to eq(['email profile https://mail.google.com/'])
        expect(params['redirect_uri']).to eq(["#{ENV.fetch('FRONTEND_URL', 'http://localhost:3000')}/google/callback"])

        # Validate state parameter exists and can be decoded back to the account
        expect(params['state']).to be_present
        decoded_account = GlobalID::Locator.locate_signed(params['state'].first, for: 'default')
        expect(decoded_account).to eq(account)
      end

      context 'when reconnecting an inbox' do
        let(:inbox) { create(:channel_email, provider: 'google', account: account).inbox }

        def authorize_inbox(inbox_id, user: administrator)
          post "/api/v1/accounts/#{account.id}/google/authorization",
               headers: user.create_new_auth_token, params: { inbox_id: inbox_id }, as: :json
        end

        { integer: ->(id) { id }, string: ->(id) { id.to_s } }.each do |type, inbox_id|
          it "signs the inbox under the reconnect purpose for an ID of type #{type}" do
            authorize_inbox(inbox_id.call(inbox.id))

            expect(response).to have_http_status(:ok)
            state = CGI.parse(URI.parse(response.parsed_body.fetch('url')).query).fetch('state').first
            expect(GlobalID::Locator.locate_signed(state, for: 'umi_google_reconnect')).to eq(inbox)
            expect(GlobalID::Locator.locate_signed(state, for: 'default')).to be_nil
            expect(GlobalID::Locator.locate_signed(state, for: 'onboarding')).to be_nil
          end
        end

        {
          'nil' => ->(_id) {},
          'empty' => ->(_id) { '' },
          'array' => ->(id) { [id] },
          'suffixed' => ->(id) { "#{id}abc" },
          'newline-terminated' => ->(id) { "#{id}\n" },
          'negative' => ->(id) { -id },
          'out-of-range' => ->(_id) { 10**30 },
          'unknown' => ->(id) { id + 1 }
        }.each do |invalidity, inbox_id|
          it "returns not found for an ID that is #{invalidity}" do
            authorize_inbox(inbox_id.call(inbox.id))

            expect(response).to have_http_status(:not_found)
          end
        end

        it 'returns not found for a Google inbox in another account' do
          foreign_inbox = create(:channel_email, provider: 'google').inbox

          authorize_inbox(foreign_inbox.id)

          expect(response).to have_http_status(:not_found)
        end

        it 'returns not found for a Microsoft inbox' do
          microsoft_inbox = create(:channel_email, :microsoft_email, account: account).inbox

          authorize_inbox(microsoft_inbox.id)

          expect(response).to have_http_status(:not_found)
        end

        it 'returns not found for a plain email inbox' do
          plain_inbox = create(:channel_email, account: account).inbox

          authorize_inbox(plain_inbox.id)

          expect(response).to have_http_status(:not_found)
        end

        it 'returns not found for a non-email inbox' do
          non_email_inbox = create(:inbox, account: account)

          authorize_inbox(non_email_inbox.id)

          expect(response).to have_http_status(:not_found)
        end

        it 'returns unauthorized for an agent' do
          authorize_inbox(inbox.id, user: agent)

          expect(response).to have_http_status(:unauthorized)
        end
      end
    end
  end
end
