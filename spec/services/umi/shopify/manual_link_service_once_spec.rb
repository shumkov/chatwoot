# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Shopify::ManualLinkService do
  describe '.link_customer_once' do
    fixture = JSON.parse(Rails.root.join('spec/fixtures/files/umi/shumabit_customer_identity.json').read)

    fixture.fetch('cases').each do |example|
      it example.fetch('name') do
        account = create(:account)
        contact = create(:contact, account: account)
        # Include identifiers as they may appear in older rows, before current model validations.
        contact.update_columns(email: nil, phone_number: nil, **example.fetch('contact').symbolize_keys) # rubocop:disable Rails/SkipsModelValidations
        example.fetch('other_contacts', []).each do |attributes|
          other = create(:contact, account: account)
          other.update_columns(email: nil, phone_number: nil, **attributes.symbolize_keys) # rubocop:disable Rails/SkipsModelValidations
        end
        hook = create(:integrations_hook, :shopify, account: account, reference_id: 'umi.myshopify.com')
        client = instance_double(ShopifyAPI::Clients::Rest::Admin)
        allow(Umi::Shopify::ClientFactory).to receive(:client_for).with(hook).and_return(client)
        allow(client).to receive(:get).and_return(instance_double(ShopifyAPI::Clients::HttpResponse,
                                                                  body: { 'customer' => example.fetch('shopify_customer') }))
        original = contact.reload.attributes
        operation = -> { described_class.link_customer_once(contact, example.fetch('customer_id')) }

        if example.fetch('verdict') == 'linked'
          operation.call
          expect(contact.reload.additional_attributes['shopify_customer_id']).to eq(example.fetch('customer_id'))
          expect(contact.attributes.slice('email', 'phone_number')).to eq(original.slice('email', 'phone_number'))
        else
          expect(&operation).to raise_error(Umi::Shopify::CommerceError, example.fetch('verdict'))
          expect(contact.reload.attributes).to eq(original)
        end
      end
    end
  end
end
