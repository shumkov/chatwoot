# frozen_string_literal: true

module Umi::Shopify::CustomerIdentity
  # Match link-chat-order.js, including its ASCII whitespace and NUL rules.
  EMAIL = /\A[^@\s\x00]+@[^@\s\x00]+\z/

  module_function

  def read!(account_id, customer_id)
    raise Umi::Shopify::CommerceError, 'customer_unreadable' unless customer_id.match?(/\A[1-9]\d*\z/)

    hook = Integrations::Hook.where(account_id: account_id, app_id: 'shopify', status: :enabled).sole
    body = Umi::Shopify::ClientFactory.client_for(hook)
                                      .get(path: "customers/#{customer_id}.json", query: { fields: 'id,email,phone,default_address' }).body
    customer = body['customer'] if body.is_a?(Hash)
    raise Umi::Shopify::CommerceError, 'customer_unreadable' unless customer.is_a?(Hash) && customer['id'].to_s == customer_id

    customer
  rescue ActiveRecord::RecordNotFound, ActiveRecord::SoleRecordExceeded, ShopifyAPI::Errors::HttpResponseError,
         Timeout::Error, IOError, SocketError, SystemCallError, JSON::ParserError, OpenSSL::SSL::SSLError
    raise Umi::Shopify::CommerceError, 'customer_unreadable'
  end

  def prove!(contact, customer)
    mine = { email: normalized_email(contact.email), phone: contact.phone_number.to_s }.reject { |_, value| value.empty? }
    raise Umi::Shopify::CommerceError, 'no_identifier' if mine.empty?

    theirs = shopify_identifiers(customer)
    mine.each do |field, value|
      raise Umi::Shopify::CommerceError, 's_missing_identifier' unless theirs[field]
      raise Umi::Shopify::CommerceError, "#{field}_differs" unless theirs[field] == value
    end
    theirs
  end

  def shopify_identifiers(customer)
    email = normalized_email(customer['email'])
    address = customer['default_address']
    address_phone = address['phone'] if address.is_a?(Hash)
    phones = [customer['phone'], address_phone]
    phone = phones.map { |value| value.to_s.strip }.find { |value| Umi::Shopify::CustomerContactMapper::E164.match?(value) }

    { email: EMAIL.match?(email) ? email : nil, phone: phone }
  end

  def identifier_in_use?(contact, email:, phone:)
    others = Contact.where(account_id: contact.account_id).where.not(id: contact.id)
    return true if phone && others.exists?(phone_number: phone)
    return false unless email

    # Historical emails can have mixed case or padding. Use the same Ruby normalization as the proof.
    others.where.not(email: nil).in_batches.any? do |batch|
      batch.pluck(:email).any? { |value| normalized_email(value) == email }
    end
  end

  def normalized_email(value)
    value.to_s.strip.downcase
  end
end
