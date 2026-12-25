# frozen_string_literal: true

require 'rails_helper'

# The visitor's browser identifies the contact by id and needs no stored details.
RSpec.describe 'Website visitor payloads', type: :request do
  let(:account) { create(:account) }
  let(:web_widget) { create(:channel_widget, account: account) }
  let(:inbox) { web_widget.inbox }
  let(:contact_inbox) { create(:contact_inbox, contact: create(:contact, account: account), inbox: inbox) }
  let(:token) { Widget::TokenService.new(payload: { source_id: contact_inbox.source_id, inbox_id: inbox.id }).generate_token }
  let(:headers) { { 'X-Auth-Token' => token } }
  let(:website) { { website_token: web_widget.website_token } }
  let(:details) { ['Known Person', 'known@example.com', '+66800000001', 'known-1', 'Secret City', 'secret-size', '987654'] }
  let!(:known) do
    create(:contact, account: account, name: 'Known Person', email: 'known@example.com', phone_number: '+66800000001', identifier: 'known-1',
                     additional_attributes: { 'city' => 'Secret City', 'shopify_customer_id' => '42', 'shopify_total_spent' => '987654' },
                     custom_attributes: { 'size' => 'secret-size', 'note' => 'x' })
  end

  def expect_no_details(payload)
    details.each { |detail| expect(payload).not_to include(detail) }
  end

  it 'identifies the contact by id when a conversation starts' do
    post '/api/v1/widget/conversations', headers: headers, as: :json,
                                         params: website.merge(contact: { email: 'known@example.com' }, message: { content: 'hello' })

    expect(response).to have_http_status(:success)
    expect(response.parsed_body['contact']).to eq('id' => known.id)
    expect(response.parsed_body['messages'].first).to include('content' => 'hello', 'sender' => { 'id' => known.id, 'type' => 'contact' })
    expect_no_details(response.body)
  end

  it 'identifies the contact by id in later requests' do
    contact_inbox.update!(contact: known)
    conversation = create(:conversation, account: account, inbox: inbox, contact: known, contact_inbox: contact_inbox)

    post '/api/v1/widget/messages', headers: headers, as: :json, params: website.merge(message: { content: 'second' })
    expect(response).to have_http_status(:success)
    expect_no_details(response.body)

    get '/api/v1/widget/messages', headers: headers, params: website
    expect(response.parsed_body['payload'].pluck('content')).to include('second')
    expect_no_details(response.body)

    post '/api/v1/widget/config', headers: headers, as: :json, params: website
    expect(response.parsed_body['contact']).to eq('id' => known.id, 'pubsub_token' => contact_inbox.pubsub_token)
    expect_no_details(response.body)

    post '/api/v1/widget/contact/destroy_custom_attributes', headers: headers, as: :json, params: website.merge(custom_attributes: ['note'])
    expect(response).to have_http_status(:success)
    expect(response.parsed_body).to eq('id' => known.id)
    expect(known.reload.custom_attributes).to eq('size' => 'secret-size')
    expect(conversation.reload.messages.count).to eq(1)
  end

  it 'summarises the contact with presence flags only' do
    contact_inbox.update!(contact: known)
    get '/api/v1/widget/contact', headers: headers, params: website
    expect(response.parsed_body).to eq('id' => known.id, 'has_email' => true, 'has_name' => true, 'has_phone_number' => true, 'identifier' => true)

    patch '/api/v1/widget/contact', headers: headers, as: :json, params: website.merge(email: 'known@example.com')
    expect(response.parsed_body).to eq('id' => known.id, 'has_email' => true, 'has_name' => true, 'has_phone_number' => true)

    known.update!(identifier: nil, email: nil)
    get '/api/v1/widget/contact', headers: headers, params: website
    expect(response.parsed_body).to eq('id' => known.id, 'has_email' => false, 'has_name' => true, 'has_phone_number' => true, 'identifier' => false)
  end

  it 'keeps the session token when an identified visitor gets a new session' do
    contact_inbox.update!(contact: known)
    patch '/api/v1/widget/contact/set_user', headers: headers, as: :json, params: website.merge(identifier: 'someone-else', name: 'Other')

    expect(response.parsed_body.keys).to match_array(%w[id has_email has_name has_phone_number widget_auth_token])
    expect(response.parsed_body['widget_auth_token']).to be_present
    expect_no_details(response.body)
  end

  it 'still returns the reason when a request is refused' do
    patch '/api/v1/widget/contact', headers: headers, as: :json, params: website.merge(additional_attributes: { umi_klaviyo_sync: {} })

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body['error']).to be_present
  end

  it 'keeps the name of the staff member who answered' do
    agent = create(:user, account: account, name: 'Staff Person')
    conversation = create(:conversation, account: account, inbox: inbox, contact: contact_inbox.contact, contact_inbox: contact_inbox)
    create(:message, account: account, conversation: conversation, message_type: :outgoing, sender: agent, content: 'answer')

    get '/api/v1/widget/messages', headers: headers, params: website

    expect(response.parsed_body['payload'].last['sender']).to include('name' => 'Staff Person', 'type' => 'user')
  end

  describe 'live updates' do
    let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: known, contact_inbox: contact_inbox) }
    let(:sent) { Hash.new { |hash, key| hash[key] = [] } }

    before do
      contact_inbox.update!(contact: known)
      allow(ActionCable.server).to receive(:broadcast) { |stream, payload| sent[stream] << payload }
    end

    it 'sends the visitor the compact sender and staff the full one' do
      message = create(:message, account: account, conversation: conversation, sender: known, content: 'live')
      ActionCableBroadcastJob.perform_now([contact_inbox.pubsub_token, 'staff-stream'], 'message.created', message.push_event_data)

      expect(sent[contact_inbox.pubsub_token].last[:data]).to include(content: 'live', sender: { id: known.id, type: 'contact' })
      expect_no_details(sent[contact_inbox.pubsub_token].to_json)
      expect(sent['staff-stream'].last[:data][:sender]).to include(name: 'Known Person', email: 'known@example.com')
    end

    it 'covers typing events and leaves public API recipients their contact' do
      api_inbox = create(:channel_api, account: account).inbox
      api_contact_inbox = create(:contact_inbox, contact: known, inbox: api_inbox)
      data = { conversation: conversation.push_event_data, user: known.push_event_data, is_private: false, account_id: account.id }
      streams = [contact_inbox.pubsub_token, api_contact_inbox.pubsub_token, 'staff-stream']
      ActionCableBroadcastJob.perform_now(streams, 'conversation.typing_on', data)

      visitor = sent[contact_inbox.pubsub_token].last[:data]
      expect(visitor[:user]).to eq(id: known.id, type: 'contact')
      expect(visitor[:conversation][:meta][:sender]).to eq(id: known.id, type: 'contact')
      expect_no_details(visitor.to_json)
      [api_contact_inbox.pubsub_token, 'staff-stream'].each do |stream|
        expect(sent[stream].last[:data][:user]).to include(name: 'Known Person', email: 'known@example.com', phone_number: '+66800000001')
      end
    end

    # The job reloads the conversation for these events, after the listener
    # already removed managed customer facts from the visitor's copy.
    it 'filters the conversation the job reloads' do
      conversation.update!(additional_attributes: { 'umi_customer_projection' => { 'facts' => { 'umi_vip' => 'yes' } } })
      ActionCableBroadcastJob.perform_now([contact_inbox.pubsub_token, 'staff-stream'], 'conversation.status_changed',
                                          { id: conversation.display_id, account_id: account.id })

      visitor = sent[contact_inbox.pubsub_token]
      expect(visitor.last[:data]).to include(id: conversation.display_id, status: 'open')
      expect_no_details(visitor.to_json)
      expect(visitor.to_json).not_to include('umi_vip')
      expect(sent['staff-stream'].to_json).to include('Known Person', 'umi_vip')
    end
  end

  # What an ordinary customer does: opens a chat, comes back to it later,
  # leaves an email, and staff see their linked Shopify customer.
  it 'lets a normal visitor return to the chat and leave an email, and staff see the linked customer' do
    agent = create(:user, account: account, role: :administrator)
    get '/widget', params: website
    session = { 'X-Auth-Token' => response.body[/window\.authToken = '([^']+)'/, 1] }
    post '/api/v1/widget/messages', headers: session, as: :json, params: website.merge(message: { content: 'first visit' })
    expect(response).to have_http_status(:success)

    get '/widget', params: website.merge(cw_conversation: session['X-Auth-Token'])
    session = { 'X-Auth-Token' => response.body[/window\.authToken = '([^']+)'/, 1] }
    get '/api/v1/widget/messages', headers: session, params: website
    expect(response.parsed_body['payload'].pluck('content')).to include('first visit')

    email_prompt = response.parsed_body['payload'].find { |message| message['content_type'] == 'input_email' }
    patch "/api/v1/widget/messages/#{email_prompt['id']}", headers: session, as: :json,
                                                           params: website.merge(contact: { email: 'known@example.com' })
    expect(response).to have_http_status(:success)
    get '/api/v1/widget/contact', headers: session, params: website
    expect(response.parsed_body).to include('id' => known.id, 'has_email' => true, 'identifier' => true)
    post '/api/v1/widget/messages', headers: session, as: :json, params: website.merge(message: { content: 'after email' })
    get '/api/v1/widget/messages', headers: session, params: website
    expect(response.parsed_body['payload'].pluck('content')).to include('first visit', 'after email')

    conversation = inbox.conversations.last
    get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}", headers: agent.create_new_auth_token, as: :json
    expect(response.parsed_body.dig('meta', 'sender')).to include('id' => known.id, 'email' => 'known@example.com')
    expect(response.parsed_body.dig('meta', 'sender', 'additional_attributes')).to include('shopify_customer_id' => '42')
  end
end
