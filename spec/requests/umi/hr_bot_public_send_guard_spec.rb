# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'HR bot public send guard', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:hr_bot) { create(:user, account: account, role: :agent) }
  let(:operator) { create(:user, account: account, role: :agent) }
  let(:bridge) { create(:user, account: account, role: :administrator) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:conversations_path) { "/api/v1/accounts/#{account.id}/conversations" }
  let(:labels_path) { "#{conversations_path}/#{conversation.display_id}/labels" }
  let(:messages_path) { "#{conversations_path}/#{conversation.display_id}/messages" }
  let(:headers) { { 'api_access_token' => hr_bot.access_token.token } }
  let(:failed) do
    create(:message, account: account, inbox: inbox, conversation: conversation, sender: operator, message_type: :outgoing, status: :failed)
  end

  around do |example|
    with_modified_env(UMI_HR_BOT_USER_ID: nil, UMI_COMMERCE_BRIDGE_USER_ID: nil, UMI_BRIDGE_PUBLIC_SEND_GUARD: nil) { example.run }
  end

  before do
    create(:inbox_member, inbox: inbox, user: hr_bot)
    ENV['UMI_HR_BOT_USER_ID'] = hr_bot.id.to_s
  end

  it 'allows a public reply with the recruitment label among other labels' do
    conversation.update!(label_list: %w[other recruitment])
    post messages_path, params: { content: 'Welcome' }, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(conversation.messages.outgoing.sole).to have_attributes(private: false, sender: hr_bot)
  end

  it 'allows the bot to keep or remove recruitment but never add it through the labels API', :aggregate_failures do
    create(:inbox_member, inbox: inbox, user: operator)
    post labels_path, params: { labels: ['recruitment'] }, headers: operator.create_new_auth_token, as: :json
    expect(response).to have_http_status(:ok)

    post labels_path, params: { labels: %w[recruitment other] }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(conversation.reload.label_list).to contain_exactly('recruitment', 'other')
    post labels_path, params: { labels: ['other'] }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(conversation.reload.label_list).to eq(['other'])

    ['recruitment', 'Recruitment', '"other,recruitment"'].each do |label|
      post labels_path, params: { labels: [label] }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(conversation.reload.label_list).to eq(['other'])
      expect(conversation.tags_on(:labels).pluck(:name)).to eq(['other'])
    end
    post messages_path, params: { content: 'Hello' }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it 'rejects recruitment in the bulk job even when customer context assigns the label list directly' do
    params = { type: 'Conversation', ids: [conversation.display_id], labels: { add: ['recruitment'] } }
    with_modified_env UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
      expect { BulkActionsJob.perform_now(account: account, user: hr_bot, params: params) }
        .to raise_error(ActiveRecord::RecordInvalid, /recruitment/)
    end
    expect(conversation.reload.label_list).to be_empty
  end

  it 'prevents a personal macro from granting recruitment and then sending a public reply' do
    actions = [
      { 'action_name' => 'add_label', 'action_params' => ['recruitment'] },
      { 'action_name' => 'send_message', 'action_params' => ['Hello'] }
    ]
    macro = create(:macro, account: account, created_by: hr_bot, visibility: :personal, actions: actions)
    perform_enqueued_jobs(only: MacrosExecutionJob) do
      post "/api/v1/accounts/#{account.id}/macros/#{macro.id}/execute",
           params: { conversation_ids: [conversation.display_id] }, headers: headers, as: :json
    end
    expect(response).to have_http_status(:ok)
    expect(MacrosExecutionJob).to have_been_performed
    expect(conversation.reload.label_list).to be_empty
    expect(conversation.messages.outgoing).to be_empty
  end

  it 'refuses a signed-in HR bot once the recruitment label is removed' do
    conversation.update!(label_list: ['recruitment'])
    conversation.update!(label_list: [])
    post messages_path, params: { content: 'Hello', private: false }, headers: hr_bot.create_new_auth_token, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(conversation.messages.outgoing).to be_empty
  end

  it 'refuses public sends before building a message, including staff commands and similar labels' do
    conversation.update!(label_list: ['recruitment-old'])
    expect(Messages::MessageBuilder).not_to receive(:new)
    [{ content: 'Hello' }, { content: 'Hello', private: 'false' }, { content: '/send-product 123', private: '0' }].each do |params|
      expect { post messages_path, params: params, headers: headers, as: :json }.not_to change(Message, :count)
      expect(response).to have_http_status(:forbidden)
    end
  end

  it 'allows private notes without a label' do
    post messages_path, params: { content: 'Note', private: true }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(conversation.messages.outgoing.sole).to have_attributes(private: true, sender: hr_bot)
  end

  it 'checks the builder user even outside a request and preserves private notes' do
    allow(Current).to receive(:user).and_return(nil)
    expect { Messages::MessageBuilder.new(hr_bot, conversation, { content: 'Hello', private: '0' }).perform }
      .to raise_error(Umi::Conversations::BridgePublicSendRefused)

    note = Messages::MessageBuilder.new(hr_bot, conversation, { content: 'Note', private: 'true' }).perform
    expect(note).to be_private
  end

  it 'checks the request user even when the builder names an operator' do
    allow(Current).to receive(:user).and_return(hr_bot)
    expect { Messages::MessageBuilder.new(operator, conversation, { content: 'Hello' }).perform }
      .to raise_error(Umi::Conversations::BridgePublicSendRefused)
  end

  it 'does not queue a retry or change the failed message outside recruitment' do
    path = "#{messages_path}/#{failed.id}/retry"
    expect { post path, headers: headers, as: :json }.not_to have_enqueued_job(SendReplyJob)
    expect(response).to have_http_status(:forbidden)
    expect(failed.reload.status).to eq('failed')
  end

  it 'refuses a product card before its separate retry handler' do
    failed.update!(content_attributes: { umi_product_card: { source_id: failed.id } })
    post "#{messages_path}/#{failed.id}/retry", headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.body).to be_empty
  end

  it 'allows a retry in recruitment' do
    conversation.update!(label_list: ['recruitment'])
    path = "#{messages_path}/#{failed.id}/retry"
    expect { post path, headers: headers, as: :json }.to have_enqueued_job(SendReplyJob).with(failed.id)
    expect(response).to have_http_status(:ok)
    expect(failed.reload.status).to eq('sent')
  end

  it 'refuses conversation creation even with a private note or no first message' do
    params = { inbox_id: inbox.id, contact_id: create(:contact, account: account).id }
    [nil, { content: 'Note', private: true }, { content: 'Hello' }].each do |message|
      expect { post conversations_path, params: params.merge(message: message).compact, headers: headers, as: :json }
        .not_to change(Conversation, :count)
      expect(response).to have_http_status(:forbidden)
    end
    expect(ContactInbox.where(inbox: inbox)).to be_empty
  end

  it 'keeps the bridge guard first and refuses bridge replies even in recruitment' do
    expect(Api::V1::Accounts::Conversations::MessagesController.ancestors.first).to eq(Umi::Conversations::BridgePublicSendGuard::Messages)
    create(:inbox_member, inbox: inbox, user: bridge)
    conversation.update!(label_list: ['recruitment'])
    with_modified_env UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s, UMI_BRIDGE_PUBLIC_SEND_GUARD: 'true' do
      post messages_path, params: { content: 'Welcome' }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      post messages_path, params: { content: 'Hello' }, headers: bridge.create_new_auth_token, as: :json
      expect(response).to have_http_status(:forbidden)
    end
  end

  it 'leaves ordinary agent conversation creation unchanged' do
    create(:inbox_member, inbox: inbox, user: operator)
    params = { inbox_id: inbox.id, contact_id: create(:contact, account: account).id, message: { content: 'Hello' } }
    expect { post conversations_path, params: params, headers: operator.create_new_auth_token, as: :json }.to change(Conversation, :count).by(1)
    expect(response).to have_http_status(:ok)
  end

  it 'leaves ordinary agent replies unchanged' do
    create(:inbox_member, inbox: inbox, user: operator)
    post messages_path, params: { content: 'Hello' }, headers: operator.create_new_auth_token, as: :json
    expect(response).to have_http_status(:ok)
    expect(conversation.messages.outgoing.sole.sender).to eq(operator)
  end

  it 'is inactive for an unset or blank HR bot id' do
    [nil, '  '].each do |value|
      with_modified_env UMI_HR_BOT_USER_ID: value do
        post messages_path, params: { content: 'Hello' }, headers: headers, as: :json
        expect(response).to have_http_status(:ok)
      end
    end
  end

  it 'rejects malformed, non-positive or shared user ids even when the bridge guard is off' do
    ['1x', '-1', '0', '1.5', bridge.id.to_s].each do |value|
      with_modified_env UMI_HR_BOT_USER_ID: value, UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s, UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false' do
        expect { Umi::Conversations::HrBotPublicSendGuard.user_id }.to raise_error(ArgumentError, /UMI_HR_BOT_USER_ID/)
      end
    end
  end
end
