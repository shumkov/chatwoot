require 'rails_helper'

RSpec.describe Umi::Shopify::CloudProductIncoming do
  let(:channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:source_id) { "wamid.#{SecureRandom.hex(8)}" }
  let(:message) { { id: source_id, from: '2423423243', timestamp: '1664799904' } }
  let(:params) do
    { object: 'whatsapp_business_account', entry: [{ changes: [{ value: {
      contacts: [{ profile: { name: 'Customer' }, wa_id: '2423423243' }], messages: [message]
    } }] }] }.with_indifferent_access
  end

  it 'shows every cart item with provider IDs but creates no Shopify purchase or payment' do
    message.merge!(type: 'order', order: { catalog_id: 'catalog-1', text: 'Please confirm sizes',
                                           product_items: [{ product_retailer_id: 'retailer-a', quantity: 2 },
                                                           { product_retailer_id: 'retailer-b', quantity: 1 }] })
    described_class = Whatsapp::IncomingMessageWhatsappCloudService
    expect { described_class.new(inbox: channel.inbox, params: params).perform }.to change(Message, :count).by(1)
    row = channel.inbox.messages.find_by!(source_id: source_id)
    expect(row).to be_incoming
    expect(row.content).to include('retailer-a × 2', 'retailer-b × 1', 'No Shopify order or payment was created')
    expect(row.content_attributes.fetch('umi_whatsapp_catalog')).to include('kind' => 'order', 'mapped' => false,
                                                                            'catalog_id' => 'catalog-1')
    expect(row.content_attributes.dig('umi_whatsapp_catalog', 'items').length).to eq(2)
    described_class.new(inbox: channel.inbox, params: params).perform
    expect(channel.inbox.messages.where(source_id: source_id).count).to eq(1)
  end

  it 'shows an unmapped product enquiry with its original customer text' do
    message.merge!(type: 'text', text: { body: 'Does it come in black?' },
                   context: { referred_product: { catalog_id: 'catalog-1', product_retailer_id: 'retailer-a' } })
    Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform
    row = channel.inbox.messages.find_by!(source_id: source_id)
    expect(row.content).to include('Does it come in black?', 'retailer-a')
    expect(row.content_attributes.fetch('umi_whatsapp_catalog')).to include('kind' => 'enquiry', 'mapped' => false)
  end

  it 'keeps a malformed cart visible for human review without inventing a variant' do
    message.merge!(type: 'order', order: { catalog_id: 'catalog-1', product_items: [] })
    Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform
    row = channel.inbox.messages.find_by!(source_id: source_id)
    expect(row.content).to include('Item details unavailable')
    expect(row.content_attributes.dig('umi_whatsapp_catalog', 'items')).to eq([])
  end

  context 'with the Shopify store connected' do
    let(:endpoint) { "https://umi-store.myshopify.com/admin/api/#{Umi::Shopify::ClientFactory::API_VERSION}/graphql.json" }
    let(:nodes) do
      [{ 'id' => 'gid://shopify/ProductVariant/43654771343407', 'title' => 'Black / S', 'price' => '900.00',
         'product' => { 'id' => 'gid://shopify/Product/10', 'title' => 'Top', 'onlineStoreUrl' => 'https://umi.store/products/top' } },
       { 'id' => 'gid://shopify/ProductVariant/555', 'title' => 'Default Title', 'price' => '1200.00',
         'product' => { 'id' => 'gid://shopify/Product/11', 'title' => 'Dress', 'onlineStoreUrl' => 'https://umi.store/products/dress' } }]
    end

    before do
      create(:integrations_hook, :shopify, account: channel.account, reference_id: 'umi-store.myshopify.com')
      stub_request(:post, endpoint).to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                                              body: { data: { shop: { currencyCode: 'THB' }, nodes: nodes } }.to_json)
    end

    it 'names each cart item from Shopify and totals a cart priced in one currency, still creating no order' do
      message.merge!(type: 'order', order: { catalog_id: '987654321', text: 'For my sister',
                                             product_items: [{ product_retailer_id: '43654771343407', quantity: 2, item_price: 900, currency: 'THB' },
                                                             { product_retailer_id: '555', quantity: '1', item_price: '1200.5', currency: 'THB' }] })
      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform
      row = channel.inbox.messages.find_by!(source_id: source_id)
      expect(row.content).to eq(<<~TEXT.chomp)
        WhatsApp catalog order received. No Shopify order or payment was created.
        Catalog: 987654321
        • Top — Black / S × 2 · 900.00 THB (variant 43654771343407)
        • Dress × 1 · 1200.50 THB (variant 555)
        Total: 3000.50 THB
        For my sister
      TEXT
      catalog = row.content_attributes.fetch('umi_whatsapp_catalog')
      expect(catalog).to include('kind' => 'order', 'mapped' => true)
      expect(catalog['items'].first).to include('retailer_id' => '43654771343407', 'title' => 'Top', 'variant_title' => 'Black / S',
                                                'url' => 'https://umi.store/products/top', 'quantity' => '2')
    end

    it 'keeps an unknown item visible and shows no total when a price or currency is missing or mixed' do
      message.merge!(type: 'order', order: { catalog_id: '987654321',
                                             product_items: [{ product_retailer_id: '43654771343407', quantity: 1, item_price: 900, currency: 'THB' },
                                                             { product_retailer_id: '777', quantity: 1, item_price: 10, currency: 'USD' },
                                                             { product_retailer_id: '555', quantity: 'many' }] })
      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform
      row = channel.inbox.messages.find_by!(source_id: source_id)
      expect(row.content).to include('• Top — Black / S × 1 · 900.00 THB (variant 43654771343407)', '• Product 777 × 1 · 10.00 USD',
                                     '• Dress × many (variant 555)')
      expect(row.content).not_to include('Total')
    end

    it 'names the product a customer asks about' do
      message.merge!(type: 'text', text: { body: 'Does it come in black?' },
                     context: { referred_product: { catalog_id: '987654321', product_retailer_id: '555' } })
      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform
      row = channel.inbox.messages.find_by!(source_id: source_id)
      expect(row.content).to eq("Does it come in black?\n[Catalog item: Dress · 1200.00 THB (variant 555)]")
      expect(row.content_attributes.fetch('umi_whatsapp_catalog')).to include(
        'kind' => 'enquiry', 'mapped' => true, 'title' => 'Dress', 'variant_title' => 'Default Title', 'url' => 'https://umi.store/products/dress'
      )
    end

    # The webhook runs inside a database transaction: a Shopify failure must leave the cart readable with raw IDs.
    it 'still records the cart and the enquiry with raw IDs when Shopify fails or times out' do
      allow(Rails.logger).to receive(:warn)
      stub_request(:post, endpoint).to_timeout
      message.merge!(type: 'order', order: { catalog_id: '987654321', product_items: [{ product_retailer_id: '555', quantity: 1 }] })
      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform
      row = channel.inbox.messages.find_by!(source_id: source_id)
      expect(row.content).to include('• Product 555 × 1', 'No Shopify order or payment was created')
      expect(row.content_attributes.dig('umi_whatsapp_catalog', 'mapped')).to be(false)

      stub_request(:post, endpoint).to_return(status: 502, body: 'Bad gateway')
      enquiry = { id: "wamid.#{SecureRandom.hex(8)}", from: '2423423243', timestamp: '1664799905', type: 'text', text: { body: 'Price?' },
                  context: { referred_product: { catalog_id: '987654321', product_retailer_id: '555' } } }
      params[:entry][0][:changes][0][:value][:messages] = [enquiry]
      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform
      row = channel.inbox.messages.find_by!(source_id: enquiry[:id])
      expect(row.content).to eq("Price?\nProduct enquiry: catalog 987654321, product 555.")
      expect(row.content_attributes.dig('umi_whatsapp_catalog', 'mapped')).to be(false)
    end

    it 'shows at most 50 cart items and says how many more there were' do
      items = (1..52).map { |n| { product_retailer_id: (1000 + n).to_s, quantity: 1, item_price: 1, currency: 'THB' } }
      message.merge!(type: 'order', order: { catalog_id: '987654321', product_items: items })
      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform
      row = channel.inbox.messages.find_by!(source_id: source_id)
      expect(row.content_attributes.dig('umi_whatsapp_catalog', 'items').length).to eq(50)
      expect(row.content).to include('2 more items not shown.')
      expect(row.content).not_to include('Total')
    end
  end
end
