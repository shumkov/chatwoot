# frozen_string_literal: true

require 'rails_helper'

# A numbered draft create links only the draft Chatwoot reads back from Shopify, and records its id as the step's
# result. A claimed read is the fresh context read right before a remote create or a QR upload.
RSpec.describe 'Numbered draft commands', type: :request do
  include_context 'with a numbered Shumabit draft'

  let(:approval_text) { '3' }
  let(:client) { instance_double(ShopifyAPI::Clients::Graphql::Admin) }
  let(:path) { "/api/v1/accounts/#{account.id}/umi/shopify/conversations/#{conversation.display_id}/draft_commands" }
  let(:source_marker) { "umi-cw-a#{account.id}-c#{conversation.display_id}-m#{approval.id}" }
  let(:shopify_draft) do
    { 'id' => 'gid://shopify/DraftOrder/99', 'name' => '#D99', 'updatedAt' => Time.current.iso8601, 'status' => 'OPEN', 'order' => nil,
      'customer' => nil, 'tags' => [source_marker],
      'customAttributes' => [{ 'key' => 'umi_chatwoot_source', 'value' => source_marker }, { 'key' => 'umi_market', 'value' => 'TH' }],
      'totalPriceSet' => { 'presentmentMoney' => { 'amount' => '2000.00', 'currencyCode' => 'THB' } },
      'lineItems' => { 'nodes' => [{ 'quantity' => 2, 'variant' => { 'id' => 'gid://shopify/ProductVariant/123' } }],
                       'pageInfo' => { 'hasNextPage' => false } } }
  end
  let(:selection) { { source_message_id: approval.id, option: 3 } }
  let(:context_read) { -> { get path, params: { source_message_id: approval.id, selection: selection }, headers: bridge_headers } }

  before do
    create(:integrations_hook, :shopify, account: account, reference_id: 'umi.myshopify.com')
    allow(Umi::Shopify::DraftLinkReconcileJob).to receive(:perform_later)
    allow(Umi::Shopify::ClientFactory).to receive(:graphql_client_for).and_return(client)
    allow(client).to receive(:query).and_return(instance_double(ShopifyAPI::Clients::HttpResponse,
                                                                body: { 'data' => { 'draftOrder' => shopify_draft } }))
  end

  it 'reads fresh context while claimed, links the draft and records its id, then answers the id only', :aggregate_failures do
    post steps_path, params: { source_message_id: approval.id, action: 'claim', option: 3 }, headers: bridge_headers, as: :json
    expect(response.parsed_body).to include('kind' => 'draft-order-create', 'command' => '/draft-order 123:2 market=TH')
    context_read.call
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include('status' => 'ready', 'contact_id' => contact.id)

    post path, params: { source_message_id: approval.id, selection: selection, contact_id: contact.id, draft_order_id: shopify_draft['id'] },
               headers: bridge_headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include('status' => 'linked', 'draft_order_id' => shopify_draft['id'])
    expect(Umi::ShopifyDraftLink.where(shopify_draft_id: '99').sole).to have_attributes(linked_by_id: staff.id)
    expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '3'))
      .to eq('state' => 'done', 'result' => { 'draft_order_id' => shopify_draft['id'] })

    with_modified_env(UMI_SHUMABIT_SELECTION_INBOX_IDS: '') { context_read.call }
    expect(response.parsed_body).to eq('status' => 'done', 'result' => { 'draft_order_id' => shopify_draft['id'] })
  end

  it 'holds the context read once the customer wrote, and never links an unclaimed step' do
    post path, params: { source_message_id: approval.id, selection: selection, contact_id: contact.id, draft_order_id: shopify_draft['id'] },
               headers: bridge_headers, as: :json
    expect(response.parsed_body).to include('status' => 'held', 'reason' => 'not_claimed')

    post steps_path, params: { source_message_id: approval.id, action: 'claim', option: 3 }, headers: bridge_headers, as: :json
    create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming, content: 'Wait')
    context_read.call
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include('status' => 'held', 'reason' => 'customer_wrote')
    expect(Umi::ShopifyDraftLink.count).to eq(0)
  end

  it 'keeps the typed command path for a typed source note' do
    typed = Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                       content: '/draft-order 123:2 market=TH')
    end
    get path, params: { source_message_id: typed.id }, headers: bridge_headers
    expect(response.parsed_body).to include('status' => 'ready')
  end
end
