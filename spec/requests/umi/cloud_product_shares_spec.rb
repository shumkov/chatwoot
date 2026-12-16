require 'rails_helper'

RSpec.describe 'Cloud staff product shares', type: :request do
  let(:account) { create(:account) }
  let(:bridge) { create(:user, account: account, role: :administrator) }
  let(:staff) { create(:user, account: account) }
  let(:channel) { create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:conversation) { create(:conversation, account: account, inbox: channel.inbox) }
  # Written from a signed-in session, as a real staff command note is.
  let(:source) do
    Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
      create(:message, account: account, inbox: channel.inbox, conversation: conversation, sender: staff, private: true,
                       message_type: :outgoing, content: '/send-product 123')
    end
  end
  let(:facts) do
    { product_id: 'gid://shopify/Product/10', title: 'Top', variant_id: '123', variant_title: 'Black / S',
      canonical_url: 'https://umi.store/products/top?variant=123', snapshot_at: Time.current.iso8601 }
  end
  let(:path) { "/api/v1/accounts/#{account.id}/umi/shopify/conversations/#{conversation.display_id}/product_shares" }
  let(:headers) { bridge.create_new_auth_token }

  before do
    allow(SendReplyJob).to receive(:perform_later)
    ENV['UMI_COMMERCE_BRIDGE_USER_ID'] = bridge.id.to_s
    ENV['UMI_COMMERCE_ACCOUNT_ID'] = account.id.to_s
    ENV['UMI_COMMERCE_CLOUD_INBOX_ID'] = channel.inbox.id.to_s
  end

  around do |example|
    with_modified_env UMI_COMMERCE_BRIDGE_USER_ID: nil, UMI_COMMERCE_ACCOUNT_ID: nil,
                      UMI_COMMERCE_CLOUD_INBOX_ID: nil, UMI_COMMERCE_CLOUD_INBOX_IDS: nil do
      example.run
    end
  end

  it 'queues one normal attributed Cloud row for a verified staff command' do
    2.times { post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json }
    expect(response).to have_http_status(:ok)
    row = conversation.messages.where(private: false, message_type: :outgoing).sole
    expect(row.content).to include('https://umi.store/products/top?variant=123&umi_cw=')
    expect(row.content_attributes.fetch('umi_product_card')).to include('requested_by' => staff.id, 'source_id' => source.id)
    expect(row.sender).to eq(bridge)
    get path, params: { source_message_id: source.id }, headers: headers
    expect(response.parsed_body).to include('status' => 'queued', 'message_id' => row.id)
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

  it 'keeps internal snapshot terminology out of the customer caption' do
    post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
    row = conversation.messages.where(private: false, message_type: :outgoing).sole
    expect(row.content).to start_with("Top\nBlack / S\nhttps://umi.store/")
    expect(row.content).not_to include('snapshot')
    expect(row.content_attributes.dig('umi_product_card', 'snapshot_at')).to be_present
  end

  it 'does not admit the same command from an unconfigured Cloud inbox' do
    with_modified_env UMI_COMMERCE_CLOUD_INBOX_ID: '6' do
      post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
    end
    expect(response).to have_http_status(:forbidden)
    expect(conversation.messages.where(private: false, message_type: :outgoing)).to be_empty
  end

  # Several Cloud numbers can serve commerce at once, so the inbox list replaces the single inbox id when set.
  it 'admits a Cloud inbox named in the inbox list even when the single inbox id points elsewhere' do
    other = channel.inbox.id + 1000
    with_modified_env UMI_COMMERCE_CLOUD_INBOX_ID: other.to_s, UMI_COMMERCE_CLOUD_INBOX_IDS: " #{other}, #{channel.inbox.id} " do
      post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
    end
    expect(response).to have_http_status(:ok)
    expect(conversation.messages.where(private: false, message_type: :outgoing).count).to eq(1)
  end

  it 'refuses a Cloud inbox missing from the inbox list even when the single inbox id names it' do
    with_modified_env UMI_COMMERCE_CLOUD_INBOX_IDS: (channel.inbox.id + 1000).to_s do
      post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
    end
    expect(response).to have_http_status(:forbidden)
    expect(conversation.messages.where(private: false, message_type: :outgoing)).to be_empty
  end

  it 'admits no Cloud inbox when the inbox list is malformed, rather than falling back to the single inbox id' do
    id = channel.inbox.id
    ['', ' ', ',', "#{id},", ",#{id}", "#{id},,#{id}", "#{id},abc", "#{id};#{id}", '0', "-#{id}", "0#{id}", "#{id}.0",
     "#{id} #{id}", "#{id}abc"].each do |list|
      with_modified_env UMI_COMMERCE_CLOUD_INBOX_IDS: list do
        post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
      end
      expect(response).to have_http_status(:forbidden), "expected #{list.inspect} to be refused"
    end
    expect(conversation.messages.where(private: false, message_type: :outgoing)).to be_empty
  end

  it 'queues a website card for a link note and refuses the other form for each note' do
    post path, params: { source_message_id: source.id, facts: facts, mode: 'link' }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    source.update!(content: '/send-product link 123')
    post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(conversation.messages.where(private: false, message_type: :outgoing)).to be_empty
    post path, params: { source_message_id: source.id, facts: facts, mode: 'link' }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    row = conversation.messages.where(private: false, message_type: :outgoing).sole
    expect(row.content_attributes['umi_product_card']).to include('mode' => 'link')
    expect(row.content).to start_with("Top\nBlack / S\nhttps://umi.store/")
  end

  it 'refuses an unknown mode, both facts and items, or neither' do
    items = [facts, facts.merge(variant_id: '456')]
    [{ facts: facts, mode: 'catalog' }, { facts: facts, mode: '' }, { facts: facts, items: items }, {},
     { items: items, mode: 'link' }].each do |body|
      post path, params: body.merge(source_message_id: source.id), headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity), body.inspect
    end
    expect(conversation.messages.where(private: false, message_type: :outgoing)).to be_empty
  end

  context 'with a catalog selection note' do
    let(:items) do
      [facts, { product_id: 'gid://shopify/Product/11', title: 'Dress', variant_id: '456', variant_title: 'Default Title',
                canonical_url: 'https://umi.store/products/dress?variant=456', snapshot_at: Time.current.iso8601 }]
    end
    let(:signed_in) do
      post new_user_session_url, params: { email: bridge.email, password: 'Password1!' }, as: :json
      response.headers.slice('access-token', 'client', 'uid')
    end

    before { source.update!(content: '/send-product 123 https://umi.store/products/dress?variant=456') }

    it 'queues one selection row that keeps each canonical URL and carries no attributed link' do
      2.times { post path, params: { source_message_id: source.id, items: items }, headers: headers, as: :json }
      expect(response).to have_http_status(:ok)
      row = conversation.messages.where(private: false, message_type: :outgoing).sole
      card = row.content_attributes.fetch('umi_product_card')
      expect(card).to include('requested_by' => staff.id, 'source_id' => source.id)
      expect(card).not_to have_key('url')
      expect(card['items'].pluck('variant_id', 'canonical_url')).to eq([%w[123 https://umi.store/products/top?variant=123],
                                                                        %w[456 https://umi.store/products/dress?variant=456]])
      expect(row.content).to eq("Catalog selection (2 items):\n• Top — Black / S\n• Dress")
    end

    it 'refuses items that differ from the note' do
      [items.reverse, items.first(1), [items.first, items.last.merge(variant_id: '789')], items + [facts.merge(variant_id: '789')]].each do |body|
        post path, params: { source_message_id: source.id, items: body }, headers: headers, as: :json
        expect(response).to have_http_status(:unprocessable_entity), body.inspect
      end
      post path, params: { source_message_id: source.id, facts: facts }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(conversation.messages.where(private: false, message_type: :outgoing)).to be_empty
    end

    it 'retries a rejected selection from a signed-in session with the same items' do
      post path, params: { source_message_id: source.id, items: items }, headers: headers, as: :json
      row = conversation.messages.find(response.parsed_body.fetch('message_id'))
      card = row.content_attributes.fetch('umi_product_card')
      row.update!(status: :failed, content_attributes: row.content_attributes.merge('umi_product_delivery' => { 'state' => 'rejected' }))
      post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{row.id}/retry", headers: signed_in
      expect(response).to have_http_status(:accepted)
      expect(row.reload.content_attributes['umi_product_card']).to eq(card)
      expect(row.content_attributes).not_to have_key('umi_product_delivery')
      expect(SendReplyJob).to have_received(:perform_later).with(row.id).at_least(:once)
    end
  end
end
