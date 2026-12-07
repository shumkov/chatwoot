require 'rails_helper'

RSpec.describe Umi::Shopify::ProductSource do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  # Written from a signed-in session, as a real staff command note is.
  let(:source) do
    Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation, sender: staff, private: true,
                       message_type: :outgoing, content: '/send-product 123')
    end
  end
  let(:facts) { { 'variant_id' => '123', 'canonical_url' => 'https://umi.store/products/top?variant=123' } }
  let(:top) { { 'variant_id' => '123', 'canonical_url' => 'https://umi.store/products/top?variant=123' } }
  let(:dress) { { 'variant_id' => '456', 'canonical_url' => 'https://umi.store/products/dress?variant=456' } }

  before { allow(SendReplyJob).to receive(:perform_later) }

  it 'returns the staff requester when the share is exactly the product the note names' do
    expect(described_class.verify!(source, facts)).to eq(staff.id)
  end

  # A plain note never verifies a link card or a list, and a link note never verifies a catalog card.
  it 'matches the website-card form in both directions' do
    expect { described_class.verify!(source, facts.merge('mode' => 'link')) }.to raise_error(ArgumentError, 'Product does not match command')
    source.update!(content: '/send-product link 123')
    expect(described_class.verify!(source, facts.merge('mode' => 'link'))).to eq(staff.id)
    expect { described_class.verify!(source, facts) }.to raise_error(ArgumentError, 'Product does not match command')
    source.update!(content: '/send-product link https://umi.store/th/products/top?variant=123')
    expect(described_class.verify!(source, facts.merge('mode' => 'link'))).to eq(staff.id)
  end

  it 'matches a catalog selection only to the same exact variants in the same order, from numeric or URL refs' do
    source.update!(content: '/send-product 123 https://umi.store/products/dress?variant=456')
    expect(described_class.verify!(source, { 'items' => [top, dress] })).to eq(staff.id)
    [{ 'items' => [dress, top] }, { 'items' => [top] }, { 'items' => [top, dress, top.merge('variant_id' => '789')] },
     { 'items' => [top, dress], 'mode' => 'link' }, { 'items' => [top, dress], 'url' => 'https://umi.store/products/top' },
     { 'items' => [top, dress.merge('canonical_url' => 'https://umi.store/products/other?variant=456')] },
     facts].each do |payload|
      expect { described_class.verify!(source, payload) }.to raise_error(ArgumentError), payload.inspect
    end
  end

  it 'never lets a single-product note verify a list' do
    expect { described_class.verify!(source, facts.merge('items' => [top, dress])) }.to raise_error(ArgumentError)
  end

  it 'rejects malformed selections and link forms before looking at the share' do
    refs = (1..31).map { |n| (1000 + n).to_s }
    {
      '/send-product link' => 'Invalid product command',
      '/send-product link 123 456' => 'Invalid product command',
      "/send-product #{refs.join(' ')}" => 'A catalog selection holds at most 30 products',
      '/send-product 123 https://umi.store/products/top?variant=123' => 'A catalog selection cannot repeat a variant',
      '/send-product 123 123' => 'A catalog selection cannot repeat a variant',
      '/send-product 123 https://umi.store/products/dress' => 'Every product in a catalog selection needs an exact variant',
      '/send-product 123 https://evil.example/products/dress?variant=456' => 'Every product in a catalog selection needs an exact variant',
      '/send-product 123 link' => 'Every product in a catalog selection needs an exact variant',
      "/send-product 123\n456" => 'Invalid product command',
      "/send-product 123\r456" => 'Invalid product command',
      '/send-product 123 456' => 'Invalid product command',
      '/send-product 123  ' => 'Invalid product command'
    }.each do |content, error|
      source.update!(content: content)
      expect { described_class.verify!(source, { 'items' => [top, dress] }) }.to raise_error(ArgumentError, error), content.inspect
    end
  end

  it 'accepts a selection of 30 variants' do
    items = (1..30).map { |n| { 'variant_id' => (1000 + n).to_s, 'canonical_url' => 'https://umi.store/products/top' } }
    source.update!(content: "/send-product #{items.pluck('variant_id').join(' ')}")
    expect(described_class.verify!(source, { 'items' => items })).to eq(staff.id)
  end
end
