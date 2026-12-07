require 'rails_helper'

RSpec.describe Umi::Shopify::VariantLookup do
  let(:account) { create(:account) }
  let!(:hook) { create(:integrations_hook, :shopify, account: account, reference_id: 'umi-store.myshopify.com') }
  let(:endpoint) { "https://umi-store.myshopify.com/admin/api/#{Umi::Shopify::ClientFactory::API_VERSION}/graphql.json" }
  let(:nodes) do
    [{ 'id' => 'gid://shopify/ProductVariant/43654771343407', 'title' => 'Black / S', 'price' => '900.00',
       'product' => { 'id' => 'gid://shopify/Product/10', 'title' => 'Top', 'handle' => 'top',
                      'onlineStoreUrl' => 'https://umi.store/products/top' } },
     nil,
     { 'id' => 'gid://shopify/ProductVariant/555', 'title' => 'Default Title', 'price' => '1200.00',
       'product' => { 'id' => 'gid://shopify/Product/11', 'title' => 'Dress', 'handle' => 'dress',
                      'onlineStoreUrl' => 'https://evil.example/products/dress' } }]
  end
  let(:reply) do
    { status: 200, headers: { 'Content-Type' => 'application/json' },
      body: { data: { shop: { currencyCode: 'THB' }, nodes: nodes } }.to_json }
  end

  it 'resolves numeric variant IDs in one batched request and keeps only umi.store links' do
    request = stub_request(:post, endpoint).with(headers: { 'X-Shopify-Access-Token' => hook.access_token }).to_return(reply)
    result = described_class.call(account.id, ['43654771343407', 'retailer-a', '43654771343407', '555', '999', '0123', ''])
    expect(request).to have_been_requested.once
    expect(WebMock).to(have_requested(:post, endpoint).with do |req|
      JSON.parse(req.body).dig('variables', 'ids') == %w[gid://shopify/ProductVariant/43654771343407 gid://shopify/ProductVariant/555
                                                         gid://shopify/ProductVariant/999]
    end)
    expect(result).to eq(
      '43654771343407' => { 'product_id' => 'gid://shopify/Product/10', 'title' => 'Top', 'variant_title' => 'Black / S',
                            'price' => '900.00', 'currency' => 'THB', 'url' => 'https://umi.store/products/top' },
      '555' => { 'product_id' => 'gid://shopify/Product/11', 'title' => 'Dress', 'variant_title' => 'Default Title',
                 'price' => '1200.00', 'currency' => 'THB', 'url' => nil }
    )
  end

  it 'uses short timeouts so a slow Shopify cannot stall the incoming webhook' do
    allow(HTTParty).to receive(:post).and_return(instance_double(HTTParty::Response, success?: true, code: 200,
                                                                                     parsed_response: { 'data' => { 'nodes' => [] } }))
    described_class.call(account.id, ['555'])
    expect(HTTParty).to have_received(:post).with(endpoint, hash_including(open_timeout: 2, read_timeout: 3))
  end

  it 'asks Shopify nothing for non-numeric IDs, a missing or disabled hook, or a shop host outside myshopify.com' do
    expect(described_class.call(account.id, %w[retailer-a 0 -5])).to eq({})
    hook.update!(reference_id: 'evil.example/x?.myshopify.com')
    expect(described_class.call(account.id, ['555'])).to eq({})
    hook.update!(reference_id: 'umi-store.myshopify.com', status: :disabled)
    expect(described_class.call(account.id, ['555'])).to eq({})
    expect(described_class.call(create(:account).id, ['555'])).to eq({})
    expect(WebMock).not_to have_requested(:post, /.*/)
  end

  it 'caps one lookup at 50 IDs' do
    stub_request(:post, endpoint).to_return(reply)
    described_class.call(account.id, (1..60).map(&:to_s))
    expect(WebMock).to(have_requested(:post, endpoint).with { |req| JSON.parse(req.body).dig('variables', 'ids').length == 50 })
  end

  it 'returns nothing, without raising, when Shopify fails, times out or answers with GraphQL errors' do
    allow(Rails.logger).to receive(:warn)
    json = { 'Content-Type' => 'application/json' }
    [{ status: 500, body: 'oops' }, { status: 200, body: { errors: [{ message: 'Throttled' }] }.to_json, headers: json },
     { status: 200, body: 'not json', headers: json }].each do |failure|
      stub_request(:post, endpoint).to_return(failure)
      expect(described_class.call(account.id, ['555'])).to eq({})
    end
    stub_request(:post, endpoint).to_timeout
    expect(described_class.call(account.id, ['555'])).to eq({})
    expect(Rails.logger).to have_received(:warn).exactly(4).times
  end
end
