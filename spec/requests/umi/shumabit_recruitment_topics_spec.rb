# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Shumabit recruitment topic', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:bridge) { create(:user, id: 9, account: account) }
  let(:operator) { create(:user, id: 11, account: account, role: :administrator) }
  let(:path) { "/api/v1/accounts/#{account.id}/umi/shumabit/conversations/#{conversation.display_id}/recruitment_topic" }
  let(:source) { create(:message, account: account, conversation: conversation, sender: conversation.contact) }
  let(:headers) { { api_access_token: bridge.access_token.token } }
  let(:submit) { ->(params = { source_message_id: source.id }) { post path, params: params, headers: headers, as: :json } }
  let(:corrections) { Umi::ConversationEvent.where(conversation_id: conversation.id, event_type: 'classification_topics_corrected') }
  let(:candidate_id) { source.id }

  around do |example|
    with_modified_env UMI_COMMERCE_ACCOUNT_ID: account.id.to_s, UMI_COMMERCE_BRIDGE_USER_ID: '9', UMI_HR_BOT_USER_ID: '10',
                      UMI_SHUMABIT_RECRUITMENT_INBOX_IDS: inbox.id.to_s, UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
      example.run
    end
  end

  before { create(:inbox_member, inbox: inbox, user: bridge) }

  it 'adds only recruitment for the bridge and leaves no operator correction, including on retry' do
    2.times do
      submit.call(source_message_id: source.id, label: 'intent-buy', labels: ['spam'])

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('status' => 'labelled')
      expect(conversation.reload.label_list).to eq(['recruitment'])
      expect(corrections).to be_empty
    end
  end

  it 'keeps an ordinary label added after the request reads the conversation and before it takes the lock' do
    source
    after_lookup = lambda do |*_, payload|
      conversation.add_labels(['call-back']) if payload.fetch(:sql).include?('"conversations"."display_id" =')
    end

    ActiveSupport::Notifications.subscribed(after_lookup, 'sql.active_record') { submit.call }

    expect(response).to have_http_status(:ok)
    expect(conversation.reload.label_list).to match_array(%w[call-back recruitment])
    expect(corrections).to be_empty
  end

  it 'returns 403 to an operator, the HR bot, and unauthenticated requests' do
    hr_bot = create(:user, id: 10, account: account)
    create(:inbox_member, inbox: inbox, user: hr_bot)

    [operator.create_new_auth_token, { api_access_token: hr_bot.access_token.token }, {}, { api_access_token: 'invalid' }].each do |credentials|
      post path, params: { source_message_id: source.id }, headers: credentials, as: :json
      expect(response).to have_http_status(:forbidden)
    end
    expect(conversation.reload.label_list).to be_empty
  end

  it 'returns 403 to the bridge outside the configured account' do
    with_modified_env(UMI_COMMERCE_ACCOUNT_ID: (account.id + 1).to_s) { submit.call }

    expect(response).to have_http_status(:forbidden)
    expect(conversation.reload.label_list).to be_empty
  end

  it 'requires a positive integer source_message_id' do
    [{}, { source_message_id: nil }, { source_message_id: 0 }, { source_message_id: -1 }, { source_message_id: 1.5 },
     { source_message_id: '1abc' }, { source_message_id: true }, { source_message_id: [1] }, { source_message_id: { id: 1 } }].each do |body|
      submit.call(body)
      expect(response).to have_http_status(:unprocessable_entity)
    end
    expect(conversation.reload.label_list).to be_empty
  end

  shared_examples 'a recruitment refusal' do |reason|
    it "refuses with #{reason} and leaves recruitment off" do
      submit.call(source_message_id: candidate_id)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq('status' => 'refused', 'reason' => reason)
      expect(conversation.reload.label_list).not_to include('recruitment')
    end
  end

  it 'fails closed for an unset, blank, malformed or nonmatching inbox list' do
    [nil, '', ' ', "#{inbox.id},0", "#{inbox.id},garbage", "#{inbox.id},", "#{inbox.id}, 2", (inbox.id + 1).to_s].each do |gate|
      with_modified_env(UMI_SHUMABIT_RECRUITMENT_INBOX_IDS: gate) { submit.call }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq('status' => 'refused', 'reason' => 'inbox')
    end
    expect(conversation.reload.label_list).to be_empty
  end

  context 'when the conversation is resolved' do
    before do
      source
      conversation.reload.update!(status: :resolved)
    end

    it_behaves_like 'a recruitment refusal', 'closed'
  end

  context 'when the contact has been redacted' do
    before { conversation.contact.update!(additional_attributes: { 'umi_profile_redacted' => true }) }

    it_behaves_like 'a recruitment refusal', 'closed'
  end

  context 'with a stale source' do
    before do
      create(:message, account: account, conversation: conversation, sender: conversation.contact, created_at: source.created_at)
    end

    it_behaves_like 'a recruitment refusal', 'source'
  end

  context 'with a source from another conversation' do
    let(:candidate_id) { create(:message, account: account).id }

    it_behaves_like 'a recruitment refusal', 'source'
  end

  [{ content_attributes: { deleted: true } }, { message_type: :outgoing }, { private: true }, { sender_type: 'User' }].each do |attributes|
    context "with a newer message carrying #{attributes.inspect}" do
      let(:ineligible) do
        sender = attributes[:sender_type] == 'User' ? operator : conversation.contact
        create(:message, account: account, conversation: conversation, sender: sender, created_at: source.created_at + 1.second, **attributes)
      end
      let(:candidate_id) { ineligible.id }

      it_behaves_like 'a recruitment refusal', 'source'

      it 'still accepts the latest eligible source' do
        ineligible
        submit.call

        expect(response).to have_http_status(:ok)
        expect(conversation.reload.label_list).to eq(['recruitment'])
      end
    end
  end

  it 'honors an operator removal even after a new public customer message' do
    conversation.add_labels(['recruitment'])
    create(:message, account: account, conversation: conversation, sender: conversation.contact, created_at: 1.minute.ago)
    post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/labels",
         params: { labels: [] }, headers: operator.create_new_auth_token, as: :json

    expect(response).to have_http_status(:ok)
    expect(corrections.sole.payload).to include('removed' => ['recruitment'], 'actor_id' => operator.id)

    submit.call

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to eq('status' => 'refused', 'reason' => 'removed_by_operator')
    expect(conversation.reload.label_list).not_to include('recruitment')
  end

  (%w[intent-buy support-refund lead-qualified lead-converted spam collaboration_request collaboration-pending] +
    Umi::Funnel::Configuration::CUSTOMER_LABELS).each do |label|
    context "with the #{label} label" do
      before { conversation.update!(label_list: [label]) }

      it_behaves_like 'a recruitment refusal', 'customer'
    end
  end

  %w[qualified order_placed purchased].each do |status|
    context "with sales status #{status}" do
      before do
        conversation.project_umi_sales_status!(status)
        conversation.update!(label_list: [])
      end

      it_behaves_like 'a recruitment refusal', 'customer'
    end
  end

  [nil, '', 'engaged', 'not_sales', 'unevaluated', 'inactive'].each do |status|
    it "allows sales status #{status.inspect} and retains source-paid-ads" do
      conversation.project_umi_sales_status!(status) unless status.nil?
      conversation.update!(label_list: ['source-paid-ads'])

      with_modified_env(UMI_SHUMABIT_RECRUITMENT_INBOX_IDS: "#{inbox.id + 1},#{inbox.id}") { submit.call }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('status' => 'labelled')
      expect(conversation.reload.label_list).to match_array(%w[recruitment source-paid-ads])
    end
  end
end
