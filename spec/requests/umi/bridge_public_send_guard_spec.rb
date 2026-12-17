# frozen_string_literal: true

require 'rails_helper'

# The bridge credential is readable by the model it runs, so with the guard on it sends nothing public natively.
RSpec.describe 'Bridge public send guard', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:bridge) { create(:user, account: account, role: :administrator) }
  let(:operator) { create(:user, account: account, role: :agent) }
  let(:contact) { create(:contact, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let(:messages_path) { "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages" }
  let(:headers) { bridge.create_new_auth_token }

  before do
    [bridge, operator].each { |user| create(:inbox_member, inbox: inbox, user: user) }
    ENV['UMI_COMMERCE_BRIDGE_USER_ID'] = bridge.id.to_s
    ENV['UMI_BRIDGE_PUBLIC_SEND_GUARD'] = 'true'
  end

  around do |example|
    with_modified_env(UMI_COMMERCE_BRIDGE_USER_ID: nil, UMI_BRIDGE_PUBLIC_SEND_GUARD: nil) { example.run }
  end

  it 'refuses a bridge public message with 403 before the builder runs, whatever the private flag says' do
    expect(Messages::MessageBuilder).not_to receive(:new)
    [{ content: 'Hello' }, { content: 'Hello', private: 'false' }, { content: 'Hello', private: '0' },
     { content: 'Hello', private: false }].each do |flag|
      expect { post messages_path, params: flag, headers: headers, as: :json }.not_to change(Message, :count)
      expect(response).to have_http_status(:forbidden), flag.inspect
      expect(response.body).to be_empty
    end
  end

  # The staff command guard would answer 422; the bridge guard runs first, so the bridge credential always gets 403.
  it 'answers a bridge public reply that starts with a staff command with 403' do
    expect { post messages_path, params: { content: '/send-product 123' }, headers: headers, as: :json }.not_to change(Message, :count)
    expect(response).to have_http_status(:forbidden)
  end

  it 'still creates bridge private notes and operator public replies' do
    post messages_path, params: { content: 'Draft', private: 'true' }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    post messages_path, params: { content: 'Hello' }, headers: operator.create_new_auth_token, as: :json
    expect(response).to have_http_status(:ok)
    expect(conversation.messages.where(private: false, message_type: :outgoing).sole.sender).to eq(operator)
  end

  it 'refuses a new conversation with a bridge public message and rolls the conversation back' do
    path = "/api/v1/accounts/#{account.id}/conversations"
    params = { inbox_id: inbox.id, contact_id: contact.id, message: { content: 'Hello' } }
    expect { post path, params: params, headers: headers, as: :json }.not_to change(Conversation, :count)
    expect(response).to have_http_status(:forbidden)
    expect(Message.where(content: 'Hello')).to be_empty

    post path, params: params.merge(message: { content: 'Note', private: true }), headers: headers, as: :json
    expect(response).to have_http_status(:ok)
  end

  it 'refuses every retry by the bridge user, including a product card' do
    failed = create(:message, account: account, inbox: inbox, conversation: conversation, sender: operator, message_type: :outgoing,
                              status: :failed)
    card = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                            status: :failed, content_attributes: { 'umi_product_card' => { 'source_id' => failed.id } })
    [failed, card].each do |message|
      post "#{messages_path}/#{message.id}/retry", headers: headers, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(message.reload.status).to eq('failed')
    end
  end

  it 'raises from a direct builder call by the bridge user for anything but a private note' do
    params = ActionController::Parameters.new(content: 'Hello', private: '0')
    expect { Messages::MessageBuilder.new(bridge, conversation, params).perform }.to raise_error(Umi::Conversations::BridgePublicSendRefused)
    note = Messages::MessageBuilder.new(bridge, conversation, ActionController::Parameters.new(content: 'Note', private: 'true')).perform
    expect(note).to be_persisted
  end

  it 'changes nothing while the guard is off' do
    with_modified_env UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false' do
      post messages_path, params: { content: 'Hello' }, headers: headers, as: :json
    end
    expect(response).to have_http_status(:ok)
  end
end
