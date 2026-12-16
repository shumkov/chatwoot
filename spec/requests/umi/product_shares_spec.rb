require 'rails_helper'

RSpec.describe 'Staff product shares', type: :request do
  let(:account) { create(:account) }
  let(:bridge) { create(:user, account: account, role: :administrator) }
  let(:staff) { create(:user, account: account) }
  let(:channel) { create(:channel_facebook_page, account: account) }
  let(:inbox) { create(:inbox, account: account, channel: channel) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  # Written from a signed-in session, as a real staff command note is.
  let(:source) do
    Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                       content: '/send-product 123')
    end
  end
  let(:facts) { { product_id: 'gid://shopify/Product/10', title: 'Top', variant_id: '123', variant_title: 'Black / S', canonical_url: 'https://umi.store/products/top?variant=123', snapshot_at: Time.current.iso8601 } }
  let(:path) { "/api/v1/accounts/#{account.id}/umi/shopify/conversations/#{conversation.display_id}/product_shares" }
  let(:headers) { bridge.create_new_auth_token }
  # Retry comes from a person in the dashboard or the mobile app: an interactive sign-in of the operator account.
  let(:signed_in) do
    post new_user_session_url, params: { email: bridge.email, password: 'Password1!' }, as: :json
    response.headers.slice('access-token', 'client', 'uid')
  end

  before do
    allow(Facebook::Messenger::Subscriptions).to receive(:subscribe).and_return(true)
    allow(SendReplyJob).to receive(:perform_later)
    ENV['UMI_COMMERCE_BRIDGE_USER_ID'] = bridge.id.to_s
    ENV['UMI_COMMERCE_ACCOUNT_ID'] = account.id.to_s
    ENV['UMI_COMMERCE_META_INBOX_ID'] = inbox.id.to_s
  end

  around do |example|
    with_modified_env UMI_COMMERCE_BRIDGE_USER_ID: nil, UMI_COMMERCE_ACCOUNT_ID: nil, UMI_COMMERCE_META_INBOX_ID: nil do
      example.run
    end
  end

  it 'binds one normal outgoing message to the current staff source and service principal, including duplicate POST and GET readback' do
    2.times { post path, params: { source_message_id: source.id, requested_by: 999, facts: facts }, headers: headers, as: :json }
    expect(response).to have_http_status(:ok)
    rows = conversation.messages.where(private: false, message_type: :outgoing)
    expect(rows.count).to eq(1), rows.map { |m| [m.id, m.content_attributes] }.inspect
    row = rows.sole
    expect(row.sender).to eq(bridge)
    expect(row.content_attributes['umi_product_card']).to include('requested_by' => staff.id, 'source_id' => source.id)
    get path, params: { source_message_id: source.id }, headers: headers
    expect(response.parsed_body).to include('status' => 'queued', 'message_id' => row.id)
  end

  it 'rejects a stale, deleted, public, nonstaff, removed staff or product-mismatched source without creating an outgoing share' do
    # Each change keeps the signed-in mark, so each refusal has only its own reason.
    signed = { Umi::SignedInNoteProvenance::KEY => staff.id }
    [{ private: false }, { content: '/send-product 456' }, { content_attributes: signed.merge('deleted' => true) },
     { content_attributes: signed.merge('shumabit_bridge' => true) }, { sender: conversation.contact }].each do |change|
      source.update!(change)
      post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(conversation.messages.where(private: false, message_type: :outgoing).where.not(id: source.id)).to be_empty
      source.update!(private: true, content: '/send-product 123', content_attributes: signed, sender: staff)
      expect(source.reload.content_attributes).to eq(signed)
    end
    account.account_users.find_by!(user_id: staff.id).destroy!
    post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'accepts the operator own command written from a signed-in session of the account the bridge token belongs to' do
    own = Umi::SignedInNoteProvenance.signed_in_sender(bridge.id) do
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true,
                       message_type: :outgoing, content: '/send-product 123')
    end
    post path, params: { source_message_id: own.id, facts: facts }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    row = conversation.messages.find(response.parsed_body.fetch('message_id'))
    expect(row.content_attributes['umi_product_card']['requested_by']).to eq(bridge.id)
  end

  # Author intervals only widen which earlier notes count as bridge drafts; new shares come from the live bridge user alone.
  it 'accepts a share only from the live bridge user while the author intervals name an earlier one' do
    earlier = create(:user, account: account, role: :administrator)
    fence = 1.hour.ago.utc.iso8601
    with_modified_env UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: "#{earlier.id}@..#{fence},#{bridge.id}@#{fence}../linked" do
      post path, params: { source_message_id: source.id, facts: facts }, headers: earlier.create_new_auth_token, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(conversation.messages.where(private: false, message_type: :outgoing)).to be_empty
      post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
    end
  end

  it 'rejects an unconfigured service principal and source from another conversation' do
    post path, params: { source_message_id: source.id, facts: facts }, headers: staff.create_new_auth_token, as: :json
    expect(response).not_to have_http_status(:ok)
    other = create(:message, account: account)
    post path, params: { source_message_id: other.id, facts: facts }, headers: headers, as: :json
    expect(response).to have_http_status(:not_found)
  end

  it 'preserves card and requester on definite-failure Retry, and blocks uncertain or queued Retry' do
    post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
    row = conversation.messages.find(response.parsed_body.fetch('message_id'))
    retry_path = "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{row.id}/retry"
    card = row.content_attributes.fetch('umi_product_card')
    session = signed_in
    %w[ambiguous dispatching accepted held].each do |state|
      row.update!(content_attributes: row.content_attributes.merge('umi_product_delivery' => { 'state' => state }))
      post retry_path, headers: session
      expect(response).to have_http_status(:conflict)
      expect(row.reload.content_attributes['umi_product_card']).to eq(card)
    end
    row.update!(status: :failed, content_attributes: row.content_attributes.merge('umi_product_delivery' => { 'state' => 'rejected' }))
    post retry_path, headers: headers
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body['error']).to eq('Retry a product card from your own signed-in Chatwoot session.')
    post retry_path, headers: session
    expect(response).to have_http_status(:accepted)
    expect(row.reload.content_attributes['umi_product_card']).to eq(card)
    expect(row.content_attributes).not_to have_key('umi_product_delivery')
  end

  # The automation writes as the same user as staff, with an access token: only a note Chatwoot marked as written from
  # a signed-in session is a staff command, the operator's own unmarked note included.
  it 'refuses a command note written with an access token, the operator own note included' do
    [staff, bridge].each do |sender|
      unsigned = create(:message, account: account, inbox: inbox, conversation: conversation, sender: sender, private: true,
                                  message_type: :outgoing, content: '/send-product 123')
      post path, params: { source_message_id: unsigned.id, facts: facts }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['text']).to eq('Staff command is unavailable')
    end
    expect(conversation.messages.where(private: false, message_type: :outgoing)).to be_empty
  end

  it 'refuses to retry a rejected card whose command note was not written from a signed-in session' do
    unsigned = create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true,
                                message_type: :outgoing, content: '/send-product 123')
    row = Umi::Shopify::ProductCardService.new(conversation: conversation, facts: facts.stringify_keys, source_id: unsigned.id,
                                               requested_by: staff.id, sender: bridge).perform
    row.update!(status: :failed, content_attributes: row.content_attributes.merge('umi_product_delivery' => { 'state' => 'rejected' }))
    post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{row.id}/retry", headers: signed_in
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['error']).to eq('Staff command is unavailable')
  end

  it 'refuses to retry a card row that is not the share its staff note created' do
    post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
    forged = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                              status: :failed, content: 'Top',
                              content_attributes: conversation.messages.find(response.parsed_body.fetch('message_id')).content_attributes
                                .merge('umi_product_delivery' => { 'state' => 'rejected' }))
    post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{forged.id}/retry", headers: signed_in
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['error']).to eq('Product card is not the share its staff note created.')
  end
end
