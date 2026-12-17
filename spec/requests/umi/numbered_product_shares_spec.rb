# frozen_string_literal: true

require 'rails_helper'

# Columns are written directly to simulate state the native paths cannot produce, such as a tampered record.
# rubocop:disable Rails/SkipsModelValidations

# A numbered product card carries only the facts Chatwoot derives from its own Shopify read, records the approval step
# that created it, and answers the persisted card message rather than its delivery state.
RSpec.describe 'Numbered product shares', type: :request do
  include_context 'with a numbered Shumabit draft'

  let(:approval_text) { '2' }
  let(:client) { instance_double(ShopifyAPI::Clients::Graphql::Admin) }
  let(:path) { "/api/v1/accounts/#{account.id}/umi/shopify/conversations/#{conversation.display_id}/product_shares" }
  let(:product) do
    { 'id' => 'gid://shopify/Product/10', 'handle' => 'top', 'title' => 'Top', 'status' => 'ACTIVE',
      'onlineStoreUrl' => 'https://umi.store/products/top', 'featuredImage' => { 'url' => 'https://cdn.shopify.com/top.jpg' },
      'variants' => { 'nodes' => [{ 'availableForSale' => true, 'sellableOnlineQuantity' => 0 },
                                  { 'availableForSale' => true, 'sellableOnlineQuantity' => 2 }] } }
  end
  let(:variants) do
    { '123' => { 'title' => 'Black / S', 'image' => { 'url' => 'https://cdn.shopify.com/top-black.jpg' } },
      '456' => { 'title' => 'Sand / M', 'image' => nil } }
  end
  let(:sellable) { 3 }
  # The bridge's numbered bodies for `/send-product 123` and `/send-product 123 456`.
  let(:payloads) { JSON.parse(file_fixture('umi/shumabit_numbered_product_shares.json').read) }
  let(:facts) { payloads.dig('single', 'facts').symbolize_keys }
  let(:bridge_body) do
    lambda do |form|
      payloads.fetch(form).merge('source_message_id' => approval.id, 'selection' => { 'source_message_id' => approval.id, 'option' => 2 })
    end
  end
  let(:selection) { { source_message_id: approval.id, option: 2 } }
  let(:share) do
    lambda { |params|
      post path, params: { source_message_id: approval.id, selection: selection }.merge(params), headers: bridge_headers, as: :json
    }
  end
  let(:claim) do
    lambda { |option = 2|
      post steps_path, params: { source_message_id: approval.id, action: 'claim', option: option }, headers: bridge_headers, as: :json
    }
  end
  let(:cards) { -> { conversation.messages.where(private: false, message_type: :outgoing) } }

  before do
    create(:integrations_hook, :shopify, account: account, reference_id: 'umi.myshopify.com')
    allow(Umi::Shopify::ClientFactory).to receive(:graphql_client_for).and_return(client)
    allow(client).to receive(:query) do |query:, variables:|
      data = if query.include?('productByIdentifier')
               { 'productByIdentifier' => variables[:handle] == product['handle'] ? product : nil }
             else
               id = variables[:id].split('/').last
               variant = variants[id]&.merge('id' => variables[:id], 'availableForSale' => true, 'sellableOnlineQuantity' => sellable,
                                             'product' => product.except('variants'))
               { 'productVariant' => variant }
             end
      instance_double(ShopifyAPI::Clients::HttpResponse, body: { 'data' => data })
    end
  end

  it 'creates the card from verified facts, binds the step into it and answers the persisted message' do
    claim.call
    post path, params: bridge_body.call('single'), headers: bridge_headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    card = cards.call.sole
    expect(response.parsed_body).to eq('status' => 'created', 'message_id' => card.id)
    expect(card.content_attributes['umi_product_card']).to include(
      'title' => 'Top', 'variant_id' => '123', 'source_id' => approval.id, 'requested_by' => staff.id,
      'selection' => { 'source_id' => approval.id, 'option' => 2, 'draft_note_id' => draft.id,
                       'command_sha256' => Digest::SHA256.hexdigest('/send-product 123') }
    )
    expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '2')).to eq('state' => 'done', 'result' => { 'message_ids' => [card.id] })
    expect(card.content_attributes['umi_product_card']).not_to have_key('snapshot_at')

    card.update!(content_attributes: card.content_attributes.merge('umi_product_delivery' => { 'state' => 'rejected' }))
    get path, params: { source_message_id: approval.id, selection: selection }, headers: bridge_headers
    expect(response.parsed_body).to eq('status' => 'done', 'result' => { 'message_ids' => [card.id] })
  end

  it 'creates a card without an image when the bridge could not confirm it' do
    claim.call
    share.call(facts: facts.merge(image_url: nil))
    expect(response).to have_http_status(:ok)
    expect(cards.call.sole.content_attributes['umi_product_card']['image_url']).to be_nil
  end

  it 'holds every payload Chatwoot cannot derive itself, before anything is created' do
    claim.call
    [
      [{ facts: facts.merge(title: 'Top!') }, 'product_mismatch'],
      [{ facts: facts.merge(image_url: 'https://cdn.shopify.com/other.jpg') }, 'product_mismatch'],
      [{ facts: facts.merge(price: { amount: '10.00', currency: 'THB', market: 'TH' }) }, 'payload_invalid'],
      [{ facts: facts.merge(snapshot_at: Time.current.iso8601) }, 'payload_invalid'],
      [{ facts: facts.merge(note: 'x') }, 'payload_invalid'],
      [{ facts: facts, note: 'x' }, 'payload_invalid'],
      [{ facts: facts.merge(canonical_url: 'https://umi.store/products/top?variant=123&utm_source=x') }, 'product_mismatch'],
      [{ facts: facts.except(:image_url) }, 'product_mismatch']
    ].each do |params, reason|
      expect { share.call(params) }.not_to change(Message, :count)
      expect(response).to have_http_status(:unprocessable_entity), params.inspect
      expect(response.parsed_body).to include('status' => 'held', 'reason' => reason), params.inspect
    end
  end

  context 'when the variant is not sellable online' do
    let(:sellable) { 0 }

    it 'holds it' do
      claim.call
      share.call(facts: facts)
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'not_sellable_online')
    end
  end

  context 'when the product is not active' do
    let(:product) { super().merge('status' => 'DRAFT') }

    it 'holds it' do
      claim.call
      share.call(facts: facts)
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'product_mismatch')
    end
  end

  context 'with a handle-only command' do
    let(:commands) { { 'send-product' => '/send-product https://umi.store/products/top' } }

    it 'creates a card without variant fields when one variant is sellable online' do
      claim.call
      share.call(facts: facts.except(:variant_id, :variant_title).merge(image_url: 'https://cdn.shopify.com/top.jpg',
                                                                        canonical_url: 'https://umi.store/products/top'))
      expect(response).to have_http_status(:ok), response.body
      expect(cards.call.sole.content_attributes['umi_product_card']).not_to include('variant_id', 'variant_title')
    end
  end

  context 'with a catalog command' do
    let(:commands) { { 'send-product' => '/send-product 123 456' } }

    it 'holds an item Chatwoot cannot derive before anything is created' do
      catalog_items = payloads.dig('catalog', 'items')
      claim.call
      [[{ 'image_url' => 'https://cdn.shopify.com/top.jpg' }, 'payload_invalid'], [{ 'price' => { 'amount' => '1' } }, 'payload_invalid'],
       [{ 'snapshot_at' => Time.current.iso8601 }, 'payload_invalid'], [{ 'title' => 'Top!' }, 'product_mismatch'],
       [{ 'canonical_url' => 'https://umi.store/products/top' }, 'product_mismatch']].each do |change, reason|
        body = bridge_body.call('catalog').merge('items' => [catalog_items.first.merge(change), catalog_items.last])
        expect { post path, params: body, headers: bridge_headers, as: :json }.not_to change(Message, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to include('status' => 'held', 'reason' => reason), change.inspect
      end
      expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '2')).to eq('state' => 'claimed')
    end

    it 'binds the step into the catalog card' do
      claim.call
      post path, params: bridge_body.call('catalog'), headers: bridge_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      card = cards.call.sole.content_attributes['umi_product_card']
      expect(card['items'].length).to eq(2)
      expect(card['selection']).to include('source_id' => approval.id, 'option' => 2)
      share.call(items: payloads.dig('catalog', 'items').map { |item| item.merge(image_url: 'https://cdn.shopify.com/top.jpg') })
      expect(response.parsed_body).to eq('status' => 'done', 'result' => { 'message_ids' => [cards.call.sole.id] })
    end
  end

  describe 'delivery and retry of a numbered card' do
    let(:card) do
      claim.call
      share.call(facts: facts)
      cards.call.sole
    end

    around do |example|
      with_modified_env(UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true') { example.run }
    end

    it 'delivers after a later customer message, because the card proves provenance, not freshness' do
      card
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming, content: 'thanks')
      provider = channel.provider_service
      allow(Whatsapp::Providers::WhatsappCloudService).to receive(:new).and_return(provider)
      allow(provider).to receive(:send_product_share).and_return('message_id' => 'wamid.card')
      Whatsapp::SendOnWhatsappService.new(message: card.reload).perform
      expect(provider).to have_received(:send_product_share).once
      expect(card.reload).to have_attributes(source_id: 'wamid.card')
      expect(card.content_attributes.dig('umi_product_delivery', 'state')).to eq('accepted')
    end

    it 'holds delivery of a card its approval record does not name, and never calls the provider' do
      card
      approval.update_columns(content_attributes: approval.content_attributes.merge(
        'umi_selection' => approval.reload.content_attributes['umi_selection'].merge('steps' => {})
      ))
      provider = channel.provider_service
      allow(Whatsapp::Providers::WhatsappCloudService).to receive(:new).and_return(provider)
      allow(provider).to receive(:send_product_share)
      Whatsapp::SendOnWhatsappService.new(message: card.reload).perform
      expect(provider).not_to have_received(:send_product_share)
      expect(card.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
      expect(card.external_error).to eq('Product card is not the one its numbered approval created.')
    end

    it 'retries only a rejected card, and only from a signed-in session' do
      create(:inbox_member, inbox: inbox, user: staff)
      card.update!(content_attributes: card.content_attributes.merge('umi_product_delivery' => { 'state' => 'accepted' }), status: :failed)
      retry_path = "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{card.id}/retry"
      post retry_path, headers: staff.create_new_auth_token, as: :json
      expect(response).to have_http_status(:forbidden)

      post new_user_session_url, params: { email: staff.email, password: 'Password1!' }, as: :json
      session = response.headers.slice('access-token', 'client', 'uid')
      post retry_path, headers: session, as: :json
      expect(response).to have_http_status(:conflict)

      card.update!(content_attributes: card.content_attributes.merge('umi_product_delivery' => { 'state' => 'rejected' }))
      post retry_path, headers: session, as: :json
      expect(response).to have_http_status(:accepted)
      expect(card.reload.content_attributes).not_to have_key('umi_product_delivery')
    end
  end
end
# rubocop:enable Rails/SkipsModelValidations
