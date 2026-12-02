# frozen_string_literal: true

require 'rails_helper'

# Staff commands such as /send-product run only from a private note. Reply is the default tab in the mobile app, so a
# command typed there would otherwise reach the customer as text.
RSpec.describe 'Staff commands typed as a public reply', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:path) { "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages" }
  let(:headers) { agent.create_new_auth_token }

  before { create(:inbox_member, inbox: inbox, user: agent) }

  def send_message(content, **params)
    post path, params: { content: content }.merge(params), headers: headers, as: :json
  end

  it 'refuses a public reply that starts with a staff command, before anything is created or sent' do
    ['/send-product 123', '/send-product', '  /draft-order 123:1 market=TH', "\n/payment-qr draft:99",
     '/send-product https://umi.store/products/top'].each do |content|
      expect { send_message(content) }.not_to change(Message, :count)
      expect(response).to have_http_status(:unprocessable_entity), content.inspect
      expect(response.parsed_body['error']).to eq('Staff commands go in a private note. This reply was not sent.')
    end
    expect(SendReplyJob).not_to have_been_enqueued
  end

  it 'refuses it for every outgoing message type, after Unicode spaces and in any letter case' do
    [['/send-product 123', 1], ['/send-product 123', '1'], ['/send-product 123', 'template'], ['/send-product 123', 3],
     ["\u00A0/send-product 123", nil], ["\u200B/send-product 123", nil], ["\uFEFF/draft-order 1:1", nil],
     ['/Send-Product 123', nil], ['/PAYMENT-QR draft:1', nil]].each do |content, type|
      expect { send_message(content, **(type.nil? ? {} : { message_type: type })) }.not_to change(Message, :count)
      expect(response).to have_http_status(:unprocessable_entity), [content, type].inspect
    end
  end

  it 'refuses it for a token request and when private is false as a string' do
    send_message('/send-product 123', private: 'false')
    expect(response).to have_http_status(:unprocessable_entity)
    post path, params: { content: '/send-product 123' }, headers: { 'api_access_token' => agent.access_token.token }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'keeps a command in a private note, and a public reply that only mentions a command' do
    send_message('/send-product 123', private: true)
    expect(response).to have_http_status(:success)
    send_message('Staff can use /send-product later.')
    expect(response).to have_http_status(:success)
    send_message('/send-products are coming soon')
    expect(response).to have_http_status(:success)
    expect(conversation.messages.where(content: '/send-product 123', private: true).count).to eq(1)
  end
end
