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

  %w[contact contact/set_user conversations].each do |endpoint|
    it "keeps the same session and response for known and unknown details on #{endpoint}", :aggregate_failures do
      visitor = contact_inbox.contact
      buyer = create(:contact, account: account, email: 'buyer@example.com', phone_number: '+66800000002')
      original = [visitor, buyer].map { |person| person.reload.attributes.except('last_activity_at', 'updated_at') }
      allow(ContactIdentifyAction).to receive(:new).and_call_original
      replies = [buyer.attributes.slice('email', 'phone_number'), { email: 'unused@example.com', phone_number: '+66800000003' }].map do |fields|
        if endpoint == 'conversations'
          message = { content: 'hello', referer_url: 'https://example.com/product' }
          post '/api/v1/widget/conversations', headers: headers, as: :json, params: website.merge(contact: fields, message: message)
          expect(response).to have_http_status(:ok)
          chat = contact_inbox.conversations.last
          expect(chat.additional_attributes['referer']).to eq('https://example.com/product')
          expect(chat.contact_id).to eq(visitor.id)
          body = response.parsed_body.except('id')
          body['messages'].each { |item| item.except!('id', 'conversation_id', 'created_at') }
          body
        else
          patch "/api/v1/widget/#{endpoint}", headers: headers, as: :json, params: website.merge(fields)
          expect(response).to have_http_status(:ok)
          expect(response.parsed_body).to eq('id' => visitor.id, 'has_email' => false, 'has_phone_number' => false, 'has_name' => true)
          response.parsed_body
        end
      end

      expect(replies.first).to eq(replies.last)
      expect(ContactIdentifyAction).not_to have_received(:new)
      expect(contact_inbox.reload.contact_id).to eq(visitor.id)
      expect([visitor, buyer].map { |person| person.reload.attributes.except('last_activity_at', 'updated_at') }).to eq(original)
    end
  end

  it 'refuses to start a chat if a staff merge removed the contact after session lookup' do
    visitor = contact_inbox.contact
    allow(Current).to receive(:contact=).and_wrap_original do |setter, contact|
      setter.call(contact)
      ContactMergeAction.new(account: account, base_contact: known, mergee_contact: visitor).perform if contact == visitor
    end

    post '/api/v1/widget/conversations', headers: headers, as: :json, params: website.merge(message: { content: 'hello' })

    expect(contact_inbox.reload.contact_id).to eq(known.id)
    expect(response).to have_http_status(:not_found)
    expect(contact_inbox.conversations).to be_empty
  end

  it 'lets staff edit and merge, then permits only the storefront entry source on the merged session', :aggregate_failures do
    agent = create(:user, account: account, role: :administrator)
    staff = agent.create_new_auth_token
    visitor = contact_inbox.contact
    saved = { email: 'staff-set@example.com', phone_number: '+66800000009' }
    patch "/api/v1/accounts/#{account.id}/contacts/#{known.id}", headers: staff, as: :json, params: saved
    expect(response).to have_http_status(:success)
    expect(known.reload.attributes.symbolize_keys).to include(saved)

    post "/api/v1/accounts/#{account.id}/actions/contact_merge", headers: staff, as: :json,
                                                                 params: { base_contact_id: known.id, mergee_contact_id: visitor.id }
    expect(response).to have_http_status(:success)
    expect(contact_inbox.reload.contact_id).to eq(known.id)
    expect(Contact.exists?(visitor.id)).to be(false)

    profile = known.reload.attributes.except('last_activity_at', 'updated_at')
    fields = { email: 'other@example.com', phone_number: '+66800000008', custom_attributes: { size: 'L' } }
    post '/api/v1/widget/conversations', headers: headers, as: :json, params: website.merge(contact: fields, message: { content: 'hello' })
    expect(response.parsed_body['contact']).to eq('id' => known.id)
    prompt = create(:message, content_type: 'input_email', account: account, inbox: inbox, conversation: contact_inbox.conversations.last)
    patch "/api/v1/widget/messages/#{prompt.id}", headers: headers, as: :json, params: website.merge(contact: fields)
    expect(prompt.reload.submitted_email).to eq(fields[:email])
    expect(known.reload.attributes.except('last_activity_at', 'updated_at')).to eq(profile)

    # A profile save would resync these fields even though only the entry source changed.
    known.reload.update_columns(location: 'Staff City', country_code: 'TH', contact_type: :visitor) # rubocop:disable Rails/SkipsModelValidations
    original = known.reload.attributes
    allow(Avatar::AvatarFromUrlJob).to receive(:perform_later)
    %w[contact contact/set_user].each_with_index do |endpoint, index|
      source = "pdp_#{index}"
      fields = { identifier: 'unsigned', email: 'other@example.com', phone_number: '+66800000008', name: 'New',
                 avatar_url: 'https://example.com/avatar.png', additional_attributes: { entry_source: 'wrong' },
                 custom_attributes: { entry_source: source, size: 'large' } }
      patch "/api/v1/widget/#{endpoint}", headers: headers, as: :json, params: website.merge(fields)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('id' => known.id, 'has_email' => true, 'has_name' => true, 'has_phone_number' => true)
      post '/api/v1/widget/contact/destroy_custom_attributes', headers: headers, as: :json, params: website.merge(custom_attributes: ['size'])
      expect(response.parsed_body).to eq('id' => known.id)
      expect(known.reload.attributes).to eq(original.merge('custom_attributes' => original['custom_attributes'].merge('entry_source' => source)))
    end
    expect(Avatar::AvatarFromUrlJob).not_to have_received(:perform_later)
  end

  it 'ignores invalid entry sources without changing the previous value' do
    visitor = contact_inbox.contact
    visitor.update!(custom_attributes: { entry_source: 'header_desktop' })
    [123, true, ['home'], { nested: 'home' }, "a\nb", '<b>home</b>', '', 'x' * 65].each do |value|
      patch '/api/v1/widget/contact', headers: headers, as: :json, params: website.merge(custom_attributes: { entry_source: value })
      expect(response).to have_http_status(:ok)
      expect(visitor.reload.custom_attributes).to eq('entry_source' => 'header_desktop')
    end
  end

  it 'limits meeting lookup to public messages in this session even without a configured integration' do
    other = create(:contact_inbox, contact: contact_inbox.contact, inbox: inbox)
    [other, contact_inbox].each do |session|
      chat = create(:conversation, account: account, inbox: inbox, contact: session.contact, contact_inbox: session)
      message = create(:message, account: account, inbox: inbox, conversation: chat, private: session == contact_inbox)
      post add_participant_to_meeting_api_v1_widget_integrations_dyte_url, headers: headers, as: :json, params: website.merge(message_id: message.id)
      expect(response).to have_http_status(:not_found)
    end
  end

  it 'identifies the session contact by id when a conversation starts' do
    contact_inbox.update!(contact: known)
    post '/api/v1/widget/conversations', headers: headers, as: :json,
                                         params: website.merge(contact: { email: 'known@example.com' }, message: { content: 'hello' })

    expect(response).to have_http_status(:success)
    expect(response.parsed_body['contact']).to eq('id' => contact_inbox.contact_id)
    sender = { 'id' => contact_inbox.contact_id, 'type' => 'contact' }
    expect(response.parsed_body['messages'].first).to include('content' => 'hello', 'sender' => sender)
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
    expect(known.reload.custom_attributes).to eq('size' => 'secret-size', 'note' => 'x')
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

  it 'keeps the session token when a signed identifier starts a new session' do
    contact_inbox.update!(contact: known)
    signature = OpenSSL::HMAC.hexdigest('sha256', web_widget.hmac_token, 'someone-else')
    fields = website.merge(identifier: 'someone-else', identifier_hash: signature)
    patch '/api/v1/widget/contact/set_user', headers: headers, as: :json, params: fields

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

  it 'keeps a returning visitor and their email answer separate from a linked customer' do
    agent = create(:user, account: account, role: :administrator)
    get '/widget', params: website
    session = { 'X-Auth-Token' => response.body[/window\.authToken = '([^']+)'/, 1] }
    post '/api/v1/widget/messages', headers: session, as: :json, params: website.merge(message: { content: 'first visit' })
    expect(response).to have_http_status(:success)

    get '/widget', params: website.merge(cw_conversation: session['X-Auth-Token'])
    session = { 'X-Auth-Token' => response.body[/window\.authToken = '([^']+)'/, 1] }
    get '/api/v1/widget/messages', headers: session, params: website
    expect(response.parsed_body['payload'].pluck('content')).to include('first visit')

    visitor_id = inbox.conversations.last.contact_id
    email_prompt = response.parsed_body['payload'].find { |message| message['content_type'] == 'input_email' }
    patch "/api/v1/widget/messages/#{email_prompt['id']}", headers: session, as: :json,
                                                           params: website.merge(contact: { email: 'known@example.com' })
    expect(response).to have_http_status(:success)
    get '/api/v1/widget/contact', headers: session, params: website
    expect(response.parsed_body).to include('id' => visitor_id, 'has_email' => false, 'identifier' => false)
    post '/api/v1/widget/messages', headers: session, as: :json, params: website.merge(message: { content: 'after email' })
    get '/api/v1/widget/messages', headers: session, params: website
    expect(response.parsed_body['payload'].pluck('content')).to include('first visit', 'after email')

    conversation = inbox.conversations.last
    get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}", headers: agent.create_new_auth_token, as: :json
    expect(response.parsed_body.dig('meta', 'sender')).to include('id' => visitor_id, 'email' => nil)
    expect(response.parsed_body.dig('meta', 'sender', 'additional_attributes')).not_to include('shopify_customer_id')
  end
end
