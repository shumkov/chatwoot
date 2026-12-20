# frozen_string_literal: true

module Umi::Shopify::OrderLinkTokenService
  PURPOSE = 'umi:shopify:order-link'
  CLAIM_PREFIX = 'UMI_SHOPIFY_ORDER_LINK_CLAIM::'
  TOKEN_TTL = 30.days
  V2_TOKEN = /\A2\.(?<nonce>[A-Za-z0-9_-]{22})\.(?<signature>[A-Za-z0-9_-]{22})\z/

  class Error < StandardError; end
  class InvalidToken < Error; end
  class Replay < Error; end

  module_function

  def mint(account_id:, conversation_id:, contact_id:)
    nonce = SecureRandom.urlsafe_base64(16, false)
    claim = {
      'v' => 2,
      'account_id' => account_id.to_i,
      'conversation_id' => conversation_id.to_i,
      'contact_id' => contact_id.to_i,
      'nonce' => nonce
    }
    raw_claim = claim.to_json
    Redis::Alfred.set(claim_key(nonce), raw_claim, ex: TOKEN_TTL.to_i)

    "2.#{nonce}.#{signature(nonce)}"
  rescue StandardError
    Redis::Alfred.delete(claim_key(nonce)) if nonce
    raise
  end

  def peek(token)
    payload = verified_payload(token.to_s)
    nonce = payload.fetch('nonce')
    raw_claim = Redis::Alfred.get(claim_key(nonce))
    raise Replay if raw_claim.blank?

    claim = JSON.parse(raw_claim)
    raise InvalidToken unless claim.is_a?(Hash)

    # v1 signed the full claim. In v2 Redis holds the IDs and enforces expiry.
    signed_fields = payload['v'] == 2 ? claim.slice('v', 'nonce') : claim
    raise InvalidToken unless signed_fields == payload

    claim.merge('raw' => raw_claim)
  rescue ActiveSupport::MessageVerifier::InvalidSignature, KeyError, JSON::ParserError
    raise InvalidToken
  end

  def consume(claim)
    # redis-namespace does not map GETDEL in the supported version, so use the
    # underlying connection while preserving its full namespace explicitly.
    consumed = Redis::Alfred.with do |conn|
      conn.redis.getdel("#{conn.full_namespace}:#{claim_key(claim.fetch('nonce'))}")
    end
    raise Replay unless consumed == claim.fetch('raw')

    true
  end

  def restore(claim)
    Redis::Alfred.set(claim_key(claim.fetch('nonce')), claim.fetch('raw'), nx: true, ex: TOKEN_TTL.to_i)
  end

  def discard(token)
    payload = verified_payload(token.to_s)
    Redis::Alfred.delete(claim_key(payload.fetch('nonce')))
    true
  rescue InvalidToken, ActiveSupport::MessageVerifier::InvalidSignature, KeyError
    false
  end

  def verified_payload(token)
    unless token.start_with?('2.')
      payload = verifier.verify(token, purpose: PURPOSE)
      raise InvalidToken unless payload['v'] == 1

      return payload
    end

    match = V2_TOKEN.match(token)
    raise InvalidToken unless match && ActiveSupport::SecurityUtils.secure_compare(signature(match[:nonce]), match[:signature])

    { 'v' => 2, 'nonce' => match[:nonce] }
  end

  def signature(nonce)
    key = Rails.application.key_generator.generate_key(PURPOSE, 32)
    digest = OpenSSL::HMAC.digest('SHA256', key, "2.#{nonce}")
    Base64.urlsafe_encode64(digest[0, 16], padding: false)
  end

  def verifier
    ActiveSupport::MessageVerifier.new(
      Rails.application.secret_key_base,
      url_safe: true,
      serializer: JSON,
      digest: 'SHA256'
    )
  end

  def claim_key(nonce)
    "#{CLAIM_PREFIX}#{nonce}"
  end
end
