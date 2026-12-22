# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Numbered Shumabit contact actions', type: :request do
  include_context 'with a numbered Shumabit draft'

  let(:approval_text) { '2' }
  let(:option) { 2 }
  let(:request_params) { { source_message_id: approval.id, selection: { source_message_id: approval.id, option: option } } }
  let(:claim) do
    -> { post steps_path, params: { source_message_id: approval.id, action: 'claim', option: option }, headers: bridge_headers, as: :json }
  end
  let(:write) { -> { post path, params: request_params, headers: bridge_headers, as: :json } }

  shared_examples 'a numbered contact write' do
    it 'commits the result with the step, with no new messages and no PII in the result' do
      claim.call
      expect(response.parsed_body).to include('kind' => commands.keys.last, 'command' => commands.values.last)
      expect { write.call }.not_to change(Message, :count)
      expect(response.parsed_body).to eq('status' => 'done', 'result' => result)

      get steps_path, params: { source_message_id: approval.id }, headers: bridge_headers
      expect(response.parsed_body.fetch('steps')).to eq('2' => { 'state' => 'done', 'result' => result })
      expect(response.body).not_to include('buyer@example.invalid', '+66812345678')
    end

    it 'reads the completed result with the gates off and preserves an operator edit on duplicate POST' do
      claim.call
      write.call
      contact.update!(name: 'Operator edit')

      with_modified_env(UMI_SHUMABIT_SELECTION_INBOX_IDS: '') do
        get path, params: request_params, headers: bridge_headers
        expect(response.parsed_body).to eq('status' => 'done', 'result' => result)
        write.call
      end
      expect(response.parsed_body).to eq('status' => 'done', 'result' => result)
      expect(contact.reload.name).to eq('Operator edit')
    end

    it 'rolls back the write if completing the claim fails' do
      claim.call
      selection = Umi::Shumabit::Selection.new(conversation, approval.id)
      allow(Umi::Shumabit::Selection).to receive(:new).and_return(selection)
      allow(selection).to receive(:complete!).and_raise(Umi::Shumabit::Selection::Held, :closed)
      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'closed')
      expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '2')).to eq('state' => 'claimed')
    end

    it 'requires a claim from the right bridge identity' do
      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'not_claimed')
      create(:inbox_member, inbox: inbox, user: staff)
      post path, params: request_params, headers: staff.create_new_auth_token, as: :json
      expect(response).to have_http_status(:forbidden)
    end

    it 'refuses a different source, a caller-reported outcome and contact fields' do
      claim.call
      post path, params: request_params.merge(selection: { source_message_id: draft.id, option: option }), headers: bridge_headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      %i[email phone name address customer_id result].each do |key|
        post path, params: request_params.merge(key => 'unapproved'), headers: bridge_headers, as: :json
        expect(response.parsed_body).to include('status' => 'held', 'reason' => 'payload_invalid')
      end
      expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '2')).to eq('state' => 'claimed')
    end

    it 'refuses a newly arrived customer message after a claim' do
      claim.call
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, content: 'Wait', message_type: :incoming)

      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'customer_wrote')
    end

    it 'refuses a changed draft after the claim' do
      claim.call
      draft.update!(content: "#{draft.content}\nEdited")

      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'target_changed')
    end

    it 'answers claimed while fresh and refuses a dispatch after the gate is turned off' do
      claim.call
      get path, params: request_params, headers: bridge_headers
      expect(response.parsed_body).to eq('status' => 'claimed')

      with_modified_env(UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false') do
        expect { write.call }.not_to(change { contact.reload.attributes })
        expect(response.parsed_body).to include('status' => 'held', 'reason' => 'inactive')
      end
    end

    it 'refuses a contact redacted after a claim' do
      claim.call
      contact.update!(additional_attributes: { 'umi_profile_redacted' => true })

      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'conversation_changed')
    end

    it 'refuses a dispatch after the run is closed' do
      claim.call
      post steps_path, params: { source_message_id: approval.id, action: 'close' }, headers: bridge_headers, as: :json
      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'not_claimed')
    end

    it 'refuses a second claim of the same step' do
      claim.call
      claim.call
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'already_claimed')
    end
  end

  context 'with a contact save' do
    let(:path) { "#{base_path}/contact_saves" }
    let(:commands) { { 'contact-save' => "/contact-save\nname: Test Buyer\nemail: Buyer@Example.Invalid\nphone: +66812345678" } }
    let(:contact) { create(:contact, account: account, name: '', email: nil, phone_number: nil) }
    let(:result) { { 'contact_id' => contact.id } }

    it_behaves_like 'a numbered contact write'

    it 'saves only fields blank on the conversation contact' do
      claim.call
      contact.update!(phone_number: '+66812345678')
      write.call
      expect(response).to have_http_status(:ok)
      expect(contact.reload).to have_attributes(name: 'Test Buyer', email: 'buyer@example.invalid', phone_number: '+66812345678')
    end

    it 'leaves a matching historical email untouched while filling other fields' do
      contact.update_columns(email: 'BUYER@EXAMPLE.INVALID') # rubocop:disable Rails/SkipsModelValidations
      claim.call
      write.call

      expect(response).to have_http_status(:ok)
      expect(contact.reload).to have_attributes(name: 'Test Buyer', email: 'BUYER@EXAMPLE.INVALID', phone_number: '+66812345678')
    end

    { name: 'Correct Name', email: 'operator@example.invalid', phone_number: '+66812345999' }.each do |field, value|
      it "holds the entire save if staff corrected #{field}" do
        claim.call
        contact.update!(field => value)
        expect { write.call }.not_to(change { contact.reload.attributes })
        expect(response.parsed_body).to include('status' => 'held', 'reason' => "#{field == :phone_number ? 'phone' : field}_conflict")
      end
    end

    { email: 'buyer@example.invalid', phone_number: '+66812345678' }.each do |field, value|
      it "holds an identifier already in use by another contact (#{field})" do
        create(:contact, :account => account, field => value)
        claim.call
        expect { write.call }.not_to(change { contact.reload.attributes })
        expect(response.parsed_body).to include('status' => 'held', 'reason' => 'identifier_in_use')
        expect(response.body).not_to include(value)
      end
    end

    it 'allows identifiers held in another account' do
      create(:contact, email: 'buyer@example.invalid', phone_number: '+66812345678')
      claim.call
      write.call
      expect(response.parsed_body).to eq('status' => 'done', 'result' => result)
      expect(contact.reload.email).to eq('buyer@example.invalid')
    end
  end

  context 'with a customer link' do
    let(:path) { "#{base_path}/customer_links" }
    let(:commands) { { 'customer-link' => '/customer-link 7712345678901' } }
    let(:contact) { create(:contact, account: account, email: 'buyer@example.invalid', phone_number: nil) }
    let(:result) { { 'shopify_customer_id' => '7712345678901' } }
    let(:client) { instance_double(ShopifyAPI::Clients::Rest::Admin) }

    before do
      create(:integrations_hook, :shopify, account: account, reference_id: 'umi.myshopify.com')
      allow(Umi::Shopify::ClientFactory).to receive(:client_for).and_return(client)
      allow(client).to receive(:get).with(path: 'customers/7712345678901.json', query: { fields: 'id,email,phone,default_address' })
                                    .and_return(instance_double(ShopifyAPI::Clients::HttpResponse, body: {
                                                                  'customer' => { 'id' => 7_712_345_678_901, 'email' => 'Buyer@Example.Invalid' }
                                                                }))
    end

    it_behaves_like 'a numbered contact write'

    it 'links the verified customer through the shared attribute update' do
      contact.update!(additional_attributes: { 'shopify_tags' => 'old', 'city' => 'Bangkok' })
      claim.call
      write.call

      expect(response).to have_http_status(:ok)
      expect(contact.reload.additional_attributes).to eq('shopify_customer_id' => '7712345678901', 'city' => 'Bangkok')
      expect(contact.email).to eq('buyer@example.invalid')
    end

    it 'holds rather than linking if staff corrects the contact email after the claim' do
      claim.call
      contact.update!(email: 'operator@example.invalid')
      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'email_differs')
    end

    it 'holds the customer link if Shopify closes the connection before returning a customer' do
      allow(client).to receive(:get).and_raise(EOFError)
      claim.call

      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'customer_unreadable')
      expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '2')).to eq('state' => 'claimed')
    end

    it 'holds if Shopify does not prove the requested customer id' do
      allow(client).to receive(:get).and_return(instance_double(ShopifyAPI::Clients::HttpResponse,
                                                                body: { 'customer' => { 'id' => 52, 'email' => 'buyer@example.invalid' } }))
      claim.call
      expect { write.call }.not_to(change { contact.reload.attributes })
      expect(response.parsed_body).to include('status' => 'held', 'reason' => 'customer_unreadable')
    end
  end
end
