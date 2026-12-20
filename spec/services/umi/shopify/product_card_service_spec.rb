# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Shopify::ProductCardService do
  let(:conversation) { create(:conversation) }
  let(:facts) do
    { 'product_id' => 'gid://shopify/Product/10', 'title' => 'Top', 'variant_id' => '123', 'variant_title' => 'Black / S',
      'image_url' => 'https://cdn.shopify.com/top.jpg', 'canonical_url' => 'https://umi.store/products/top?variant=123',
      'snapshot_at' => Time.current.iso8601 }
  end

  before do
    allow(SendReplyJob).to receive(:perform_later)
    allow_any_instance_of(Message).to receive(:reindex_for_search).and_return(true) # rubocop:disable RSpec/AnyInstance
  end

  it 'persists an ordinary readable message and one immutable attributed card snapshot' do
    message = described_class.new(conversation: conversation, facts: facts, source_id: 45, requested_by: 7).perform
    message.reload
    card = message.content_attributes.fetch('umi_product_card')
    uri = URI.parse(card.fetch('url'))
    token = URI.decode_www_form(uri.query).to_h.fetch('umi_cw')
    expect(token.length).to eq(47)
    expect(Umi::Shopify::OrderLinkTokenService.peek(token)).to include('v' => 2, 'conversation_id' => conversation.id)
    expect(URI.decode_www_form(uri.query).count { |key, _| key == 'umi_cw' }).to eq(1)
    expect(message.content_type).to eq('text')
    expect(message.content).to eq('Card: Top · Black / S · View product. No price shown.')
    expect(card).to include('source_id' => 45, 'requested_by' => 7, 'version' => 1)
    expect(card).not_to have_key('price')
  end

  # Staff read this summary on the Instagram or Messenger row; the customer sees the card. It never claims a price or
  # availability the card does not show.
  it 'summarises the card for staff with the price it shows, or says none is shown' do
    priced = facts.merge('price' => { 'amount' => '900.00', 'currency' => 'THB', 'market' => 'TH' })
    message = described_class.new(conversation: conversation, facts: priced, source_id: 45, requested_by: 7).perform
    expect(message.content).to eq('Card: Top · Black / S · 900.00 THB (TH). View product.')
    product_level = facts.except('variant_id', 'variant_title').merge('canonical_url' => 'https://umi.store/products/top')
    message = described_class.new(conversation: conversation, facts: product_level, source_id: 46, requested_by: 7).perform
    expect(message.content).to eq('Card: Top · View product. No price shown.')
  end

  it 'keeps the WhatsApp caption it sends: title, variant, price and the attributed link' do
    whatsapp = create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false)
    chat = create(:conversation, account: whatsapp.account, inbox: whatsapp.inbox)
    priced = facts.merge('price' => { 'amount' => '900.00', 'currency' => 'THB', 'market' => 'TH' })
    message = described_class.new(conversation: chat, facts: priced, source_id: 45, requested_by: 7).perform
    url = message.content_attributes.dig('umi_product_card', 'url')
    expect(message.content).to eq("Top\nBlack / S\n900.00 THB (TH)\n#{url}")
  end

  it 'fails closed before a message exists when attribution cannot be minted' do
    allow(Umi::Shopify::OrderLinkTokenService).to receive(:mint).and_raise(Redis::CannotConnectError)
    expect do
      expect { described_class.new(conversation: conversation, facts: facts, source_id: 45, requested_by: 7).perform }
        .to raise_error(Redis::CannotConnectError)
    end.not_to change(Message, :count)
  end

  it 'keeps the website-card mode on the card and the same WhatsApp caption' do
    whatsapp = create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false)
    chat = create(:conversation, account: whatsapp.account, inbox: whatsapp.inbox)
    message = described_class.new(conversation: chat, facts: facts, mode: 'link', source_id: 45, requested_by: 7).perform
    url = message.content_attributes.dig('umi_product_card', 'url')
    expect(message.content_attributes['umi_product_card']).to include('mode' => 'link')
    expect(url).to include('umi_cw=')
    expect(message.content).to eq("Top\nBlack / S\n#{url}")
    plain = described_class.new(conversation: chat, facts: facts, source_id: 46, requested_by: 7).perform
    expect(plain.content_attributes['umi_product_card']).not_to have_key('mode')
  end

  context 'with a catalog selection' do
    let(:items) do
      [{ 'product_id' => 'gid://shopify/Product/10', 'title' => 'Top', 'variant_id' => '123', 'variant_title' => 'Black / S',
         'canonical_url' => 'https://umi.store/products/top?variant=123', 'snapshot_at' => Time.current.iso8601, 'image_url' => 'x' },
       { 'product_id' => 'gid://shopify/Product/11', 'title' => 'Dress', 'variant_id' => 456, 'variant_title' => 'Default Title',
         'canonical_url' => 'https://umi.store/products/dress?variant=456', 'snapshot_at' => Time.current.iso8601 }]
    end

    # The customer adds catalog items to a WhatsApp cart, so no attributed link is minted; each item keeps its canonical
    # URL so delivery and retry can match it against the staff note again.
    it 'persists the exact variants with their canonical URLs, mints no attribution and summarises them for staff' do
      allow(Umi::Shopify::OrderLinkTokenService).to receive(:mint)
      message = described_class.new(conversation: conversation, items: items, source_id: 45, requested_by: 7).perform
      card = message.reload.content_attributes.fetch('umi_product_card')
      expect(Umi::Shopify::OrderLinkTokenService).not_to have_received(:mint)
      expect(card).to include('version' => 1, 'source_id' => 45, 'requested_by' => 7)
      expect(card).not_to have_key('url')
      expect(card['items'].pluck('variant_id', 'canonical_url')).to eq([%w[123 https://umi.store/products/top?variant=123],
                                                                        %w[456 https://umi.store/products/dress?variant=456]])
      expect(card['items'].first).not_to have_key('image_url')
      expect(message.content).to eq("Catalog selection (2 items):\n• Top — Black / S\n• Dress")
    end

    it 'refuses a selection that is too short, too long, repeated, untitled, inexact or off the UMI store' do
      many = (1..31).map { |n| items.first.merge('variant_id' => (1000 + n).to_s) }
      [items.first(1), many, [items.first, items.first.merge('title' => 'Again')], [items.first, items.last.merge('title' => ' ')],
       [items.first, items.last.merge('variant_id' => 'abc')], [items.first, items.last.merge('variant_id' => nil)],
       [items.first, items.last.merge('canonical_url' => 'https://evil.example/products/dress')],
       [items.first, items.last.merge('canonical_url' => 'not a url')]].each do |selection|
        expect { described_class.new(conversation: conversation, items: selection, source_id: 45, requested_by: 7).perform }
          .to raise_error(ArgumentError)
      end
      expect(conversation.messages.count).to eq(0)
    end

    it 'refuses a share that is both or neither, or a link mode on a selection' do
      expect { described_class.new(conversation: conversation, facts: facts, items: items, source_id: 45, requested_by: 7) }
        .to raise_error(ArgumentError)
      expect { described_class.new(conversation: conversation, source_id: 45, requested_by: 7) }.to raise_error(ArgumentError)
      expect { described_class.new(conversation: conversation, items: items, mode: 'link', source_id: 45, requested_by: 7) }
        .to raise_error(ArgumentError)
      expect { described_class.new(conversation: conversation, facts: facts, mode: 'catalog', source_id: 45, requested_by: 7) }
        .to raise_error(ArgumentError)
    end
  end
end
