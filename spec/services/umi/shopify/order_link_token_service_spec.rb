# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Shopify::OrderLinkTokenService do
  let(:storage) { {} }

  before do
    allow(Redis::Alfred).to receive(:set) do |key, value, **options|
      next false if options[:nx] && storage.key?(key)

      storage[key] = value
      true
    end
    allow(Redis::Alfred).to receive(:get) { |key| storage[key] }
    allow(Redis::Alfred).to receive(:delete) { |key| storage.delete(key) }
    allow(Redis::Alfred).to receive(:with) do |&block|
      store = storage
      redis = Object.new
      redis.define_singleton_method(:getdel) do |namespaced_key|
        store.delete(namespaced_key.split(':', 2).last)
      end
      connection = Struct.new(:full_namespace, :redis).new('test', redis)
      block.call(connection)
    end
  end

  it 'signs a compact v2 token and allows exactly one atomic consume' do
    token = described_class.mint(account_id: 1, conversation_id: 2, contact_id: 3)
    expect(token).to match(/\A2\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{22}\z/)
    claim = described_class.peek(token)

    expect(claim).to include('v' => 2, 'nonce' => token.split('.')[1], 'account_id' => 1, 'conversation_id' => 2, 'contact_id' => 3)
    expect(Redis::Alfred).to have_received(:set).with(described_class.claim_key(claim['nonce']), claim['raw'], ex: 30.days.to_i)
    expect(described_class.consume(claim)).to be(true)
    expect { described_class.consume(claim) }.to raise_error(described_class::Replay)
    expect { described_class.peek(token) }.to raise_error(described_class::Replay)
  end

  it 'rejects a changed nonce or signature without discarding either claim' do
    token = described_class.mint(account_id: 1, conversation_id: 2, contact_id: 3)
    other = described_class.mint(account_id: 1, conversation_id: 4, contact_id: 5)
    _, nonce, signature = token.split('.')
    _, other_nonce, other_signature = other.split('.')

    ["2.#{nonce}.#{other_signature}", "2.#{other_nonce}.#{signature}", "#{token}."].each do |invalid|
      expect { described_class.peek(invalid) }.to raise_error(described_class::InvalidToken)
      expect(described_class.discard(invalid)).to be(false)
    end
    expect(storage.size).to eq(2)
  end

  it 'requires the stored version and nonce to match the signed token' do
    token = described_class.mint(account_id: 1, conversation_id: 2, contact_id: 3)
    key = storage.keys.sole
    claim = JSON.parse(storage.fetch(key))
    [claim.merge('v' => 1), claim.merge('nonce' => 'different')].each do |invalid|
      storage[key] = invalid.to_json
      expect { described_class.peek(token) }.to raise_error(described_class::InvalidToken)
    end
  end

  context 'with a previously issued v1 link' do
    let(:payload) { { 'v' => 1, 'account_id' => 1, 'conversation_id' => 2, 'contact_id' => 3, 'nonce' => SecureRandom.urlsafe_base64(32) } }
    let(:token) do
      verifier = ActiveSupport::MessageVerifier.new(Rails.application.secret_key_base, url_safe: true, serializer: JSON, digest: 'SHA256')
      verifier.generate(payload, purpose: 'umi:shopify:order-link', expires_in: 30.days)
    end

    before { storage[described_class.claim_key(payload['nonce'])] = payload.to_json }

    it 'verifies and consumes the original claim once' do
      claim = described_class.peek(token)
      expect(claim).to eq(payload.merge('raw' => payload.to_json))
      expect(described_class.consume(claim)).to be(true)
      expect { described_class.peek(token) }.to raise_error(described_class::Replay)
    end

    it 'discards the original claim' do
      expect(described_class.discard(token)).to be(true)
      expect(storage).to be_empty
    end

    it 'honors the original signed expiration even if the claim remains in Redis' do
      issued = token
      travel 29.days do
        expect(described_class.peek(issued)).to include(payload)
      end
      travel 31.days do
        expect { described_class.peek(issued) }.to raise_error(described_class::InvalidToken)
        expect(described_class.discard(issued)).to be(false)
      end
    end

    it 'still checks the entire signed payload' do
      storage[described_class.claim_key(payload['nonce'])] = payload.merge('contact_id' => 4).to_json
      expect { described_class.peek(token) }.to raise_error(described_class::InvalidToken)
    end
  end

  it 'can restore a claim after a transient database failure' do
    token = described_class.mint(account_id: 1, conversation_id: 2, contact_id: 3)
    claim = described_class.peek(token)
    described_class.consume(claim)

    described_class.restore(claim)

    expect(described_class.peek(token)).to include('nonce' => claim['nonce'])
  end

  it 'does not overwrite a live claim while restoring' do
    token = described_class.mint(account_id: 1, conversation_id: 2, contact_id: 3)
    claim = described_class.peek(token)
    described_class.consume(claim)
    storage[described_class.claim_key(claim['nonce'])] = 'live-claim'

    expect(described_class.restore(claim)).to be(false)
    expect(storage[described_class.claim_key(claim['nonce'])]).to eq('live-claim')
  end

  it 'discards a minted claim when the message rewrite is not applied' do
    token = described_class.mint(account_id: 1, conversation_id: 2, contact_id: 3)

    expect(described_class.discard(token)).to be(true)
    expect { described_class.peek(token) }.to raise_error(described_class::Replay)
  end
end
