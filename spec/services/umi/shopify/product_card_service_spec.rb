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
    expect(Umi::Shopify::OrderLinkTokenService.peek(token)).to include('conversation_id' => conversation.id)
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
end
