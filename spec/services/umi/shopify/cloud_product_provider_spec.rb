require 'rails_helper'

RSpec.describe Umi::Shopify::CloudProductProvider do
  let(:channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:service) { channel.provider_service }
  let(:url) { 'https://umi.store/products/top?variant=123&umi_cw=token' }
  let(:card) do
    { 'version' => 1, 'title' => 'Top', 'variant_id' => '123', 'variant_title' => 'Black / S',
      'image_url' => 'https://cdn.example.com/top.jpg', 'url' => url }
  end
  let(:message) { instance_double(Message, inbox_id: channel.inbox.id, content_attributes: { 'umi_product_card' => card }) }
  let(:catalogs) { "#{channel.inbox.id}:987654321" }
  let(:requests) { [] }
  let(:responses) { [] }
  let(:accepted) { instance_double(HTTParty::Response, success?: true, code: 200, parsed_response: { 'messages' => [{ 'id' => 'wamid.share' }] }) }
  let(:not_in_catalog) do
    instance_double(HTTParty::Response, success?: false, code: 400, parsed_response: { 'error' => {
                      'code' => 131_009, 'message' => '(#131009) Parameter value is not valid',
                      'error_data' => { 'details' => 'Product with retailer id 123 not found in catalog 987654321' }
                    } })
  end

  before do
    allow(HTTParty).to receive(:post) do |_url, options|
      requests << JSON.parse(options.fetch(:body))
      response = responses.shift
      raise response if response.is_a?(Exception)

      response
    end
  end

  around do |example|
    with_modified_env(UMI_WHATSAPP_CATALOG_IDS: catalogs) { example.run }
  end

  it 'sends one exact variant as a native catalog product card with no header and no raw link' do
    responses << accepted
    expect(service.send_product_share('66123456789', message)).to eq('message_id' => 'wamid.share', 'format' => 'product')
    expect(requests.length).to eq(1)
    expect(requests.last).to include('type' => 'interactive', 'to' => '66123456789',
                                     'messaging_account_id' => channel.provider_config['business_account_id'])
    expect(requests.last.fetch('interactive')).to eq(
      'type' => 'product', 'body' => { 'text' => 'Top · Black / S' }, 'footer' => { 'text' => 'UMI' },
      'action' => { 'catalog_id' => '987654321', 'product_retailer_id' => '123' }
    )
  end

  it 'writes the card text from the card: no Default Title, an optional price, never empty and at most 1024 characters' do
    responses.push(accepted, accepted, accepted)
    card['variant_title'] = 'Default Title'
    service.send_product_share('66123456789', message)
    card['price'] = { 'amount' => '900.00', 'currency' => 'THB', 'market' => 'TH' }
    service.send_product_share('66123456789', message)
    card['title'] = 'Linen ' * 300
    service.send_product_share('66123456789', message)
    texts = requests.map { |request| request.dig('interactive', 'body', 'text') }
    expect(texts[0]).to eq('Top')
    expect(texts[1]).to eq('Top · 900.00 THB (TH)')
    expect(texts[2].length).to eq(1024)
    expect(texts[2]).to end_with('…')
  end

  it 'sends a website card when staff asked for a link, even with a catalog configured' do
    responses << accepted
    card['mode'] = 'link'
    expect(service.send_product_share('66123456789', message)).to eq('message_id' => 'wamid.share', 'format' => 'cta_url')
    expect(requests.last.fetch('interactive')).to eq(
      'type' => 'cta_url', 'header' => { 'type' => 'image', 'image' => { 'link' => card['image_url'] } },
      'body' => { 'text' => 'Top · Black / S' }, 'footer' => { 'text' => 'umi.store' },
      'action' => { 'name' => 'cta_url', 'parameters' => { 'display_text' => 'View product', 'url' => url } }
    )
  end

  it 'sends a website card for a product-level share that names no variant' do
    responses << accepted
    card.delete('variant_id')
    expect(service.send_product_share('66123456789', message)).to include('format' => 'cta_url')
    expect(requests.last.dig('interactive', 'type')).to eq('cta_url')
  end

  context 'without a catalog for the inbox' do
    let(:catalogs) { "#{channel.inbox.id + 1}:987654321" }

    it 'sends a website card' do
      responses << accepted
      expect(service.send_product_share('66123456789', message)).to include('format' => 'cta_url')
      expect(requests.last.dig('interactive', 'type')).to eq('cta_url')
    end

    it 'refuses a catalog selection without any request instead of falling back to a website card' do
      card.replace('version' => 1, 'items' => [{ 'title' => 'Top', 'variant_id' => '123' }, { 'title' => 'Dress', 'variant_id' => '456' }])
      expect(service.send_product_share('66123456789', message)).to eq(
        'error' => { 'message' => 'WhatsApp catalog is not configured for this inbox.' }, 'format' => 'product_list'
      )
      expect(requests).to be_empty
    end
  end

  context 'when Meta answers that the variant is not in the catalog' do
    it 'logs the catalog problem and sends the same product as a website card in the same attempt' do
      responses.push(not_in_catalog, accepted)
      allow(Rails.logger).to receive(:warn)
      expect(service.send_product_share('66123456789', message)).to eq(
        'message_id' => 'wamid.share', 'format' => 'cta_url_fallback', 'fallback_code' => 131_009
      )
      expect(requests.map { |request| request.dig('interactive', 'type') }).to eq(%w[product cta_url])
      expect(requests.last.dig('interactive', 'action', 'parameters', 'url')).to eq(url)
      expect(Rails.logger).to have_received(:warn).with(
        a_string_including("inbox_id=#{channel.inbox.id}", 'catalog_id=987654321', 'variant_id=123', 'not found in catalog')
      )
    end

    it 'records the website card rejection, not the first catalog error' do
      rejected = instance_double(HTTParty::Response, success?: false, code: 400,
                                                     parsed_response: { 'error' => { 'code' => 131_047, 'message' => 'Re-engagement message' } })
      responses.push(not_in_catalog, rejected)
      expect(service.send_product_share('66123456789', message)).to eq(
        'error' => { 'code' => 131_047, 'message' => 'Re-engagement message' }, 'format' => 'cta_url_fallback', 'fallback_code' => 131_009
      )
    end

    it 'leaves an unknown website card outcome unknown instead of reusing the catalog rejection' do
      unavailable = instance_double(HTTParty::Response, success?: false, code: 502, parsed_response: '<html>Bad gateway</html>')
      responses.push(not_in_catalog, unavailable)
      expect(service.send_product_share('66123456789', message)).to eq({})
      responses.push(not_in_catalog, Net::ReadTimeout.new)
      expect { service.send_product_share('66123456789', message) }.to raise_error(Net::ReadTimeout)
      expect(requests.length).to eq(4)
    end
  end

  # A second send is only safe when Meta definitely refused the catalog item; any other failure keeps its own outcome.
  [
    ['an auth error', false, 401, { 'error' => { 'code' => 190, 'message' => 'Invalid token' } }, 'rejected'],
    ['a closed window', false, 400, { 'error' => { 'code' => 131_047, 'message' => 'Re-engagement message' } }, 'rejected'],
    ['a rate limit', false, 429, { 'error' => { 'code' => 130_429, 'message' => 'Rate limit hit' } }, 'rejected'],
    ['a permission error', false, 403, { 'error' => { 'code' => 10, 'message' => 'Permission denied' } }, 'rejected'],
    ['a server error that names 131009', false, 500, { 'error' => { 'code' => 131_009, 'message' => 'Server' } }, 'rejected'],
    ['a 200 that names 131009', true, 200, { 'error' => { 'code' => 131_009, 'message' => 'Odd' } }, 'rejected'],
    ['a 400 that still carries a message ID', false, 400,
     { 'messages' => [{ 'id' => 'wamid.x' }], 'error' => { 'code' => 131_009, 'message' => 'Odd' } }, 'rejected'],
    ['an empty body', false, 400, nil, 'ambiguous']
  ].each do |description, success, code, payload, outcome|
    it "does not fall back to a website card after #{description}" do
      responses << instance_double(HTTParty::Response, success?: success, code: code, parsed_response: payload)
      expected = outcome == 'rejected' ? include('error', 'format' => 'product') : eq({})
      expect(service.send_product_share('66123456789', message)).to expected
      expect(requests.length).to eq(1)
    end
  end

  it 'does not fall back after a timeout' do
    responses << Net::ReadTimeout.new
    expect { service.send_product_share('66123456789', message) }.to raise_error(Net::ReadTimeout)
    expect(requests.length).to eq(1)
  end

  it 'sends a catalog selection as one product list of the exact variants' do
    responses << accepted
    card.replace('version' => 1, 'items' => [
                   { 'title' => 'Top', 'variant_id' => '123', 'variant_title' => 'Black / S', 'canonical_url' => 'https://umi.store/products/top' },
                   { 'title' => 'Dress', 'variant_id' => '456', 'variant_title' => 'Default Title', 'canonical_url' => 'https://umi.store/products/dress' }
                 ])
    expect(service.send_product_share('66123456789', message)).to eq('message_id' => 'wamid.share', 'format' => 'product_list')
    expect(requests.last['messaging_account_id']).to eq(channel.provider_config['business_account_id'])
    expect(requests.last.fetch('interactive')).to eq(
      'type' => 'product_list', 'header' => { 'type' => 'text', 'text' => 'UMI Selection' },
      'body' => { 'text' => "• Top · Black / S\n• Dress" }, 'footer' => { 'text' => 'UMI' },
      'action' => { 'catalog_id' => '987654321', 'sections' => [{
        'title' => 'Recommended for you', 'product_items' => [{ 'product_retailer_id' => '123' }, { 'product_retailer_id' => '456' }]
      }] }
    )
  end

  it 'never falls back to a website card when Meta refuses a whole catalog selection' do
    responses << not_in_catalog
    card.replace('version' => 1, 'items' => [{ 'title' => 'Top', 'variant_id' => '123' }, { 'title' => 'Dress', 'variant_id' => '456' }])
    expect(service.send_product_share('66123456789', message)).to include('error' => hash_including('code' => 131_009), 'format' => 'product_list')
    expect(requests.length).to eq(1)
  end
end
