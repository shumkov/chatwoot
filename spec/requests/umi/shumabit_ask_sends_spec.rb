# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Shumabit Ask sends', type: :request do
  let(:account) { create(:account, id: 1) }
  let(:bridge) { create(:user, id: 9, account: account) }
  let(:inbox) { create(:inbox, :with_email, account: account) }
  let(:contact) { create(:contact, account: account, email: 'customer@example.com') }
  let(:path) { "/api/v1/accounts/#{account.id}/umi/shumabit/ask_sends" }
  let(:go_ref) { 'ask:Example1' }
  let(:target) { { contact_id: contact.id, inbox_id: inbox.id } }
  let(:payload) { { go_ref: go_ref, kind: 'email_new', target: target, recipient: contact.email, subject: 'Your order', body: 'Hello there.' } }
  let(:request_ask) do
    lambda do |method, route, data = nil, time: Time.current.to_i, sign: true|
      raw = data ? JSON.generate(data) : ''
      headers = { 'api_access_token' => bridge.access_token.token, 'CONTENT_TYPE' => 'application/json' }
      signed = ['v1', method.to_s.upcase, route.split('?').first, account.id, time, Digest::SHA256.hexdigest(raw)].join(',')
      headers['X-UMI-Ask-Send'] = "v1,#{time},#{OpenSSL::HMAC.hexdigest('SHA256', 'test-signing-key', signed)}" if sign
      public_send(method, route, params: raw.presence, headers: headers)
    end
  end

  around do |example|
    with_modified_env(
      'UMI_COMMERCE_BRIDGE_USER_ID' => '9', 'UMI_BRIDGE_PUBLIC_SEND_GUARD' => 'true',
      'UMI_SHUMABIT_ASK_SEND_HMAC_KEY' => 'test-signing-key', 'UMI_SHUMABIT_ASK_SEND_INBOX_IDS' => inbox.id.to_s,
      'UMI_SHUMABIT_ASK_SEND_CANARY_CONTACT_IDS' => '', 'UMI_SHUMABIT_ASK_SEND_HOURLY_CAP' => '20'
    ) { example.run }
  end

  it 'requires a fresh signature even with the bridge token', :aggregate_failures do
    request_ask.call(:post, path, payload, sign: false)
    expect(response).to have_http_status(:forbidden)
    request_ask.call(:post, path, payload, time: 61.seconds.ago.to_i)
    expect(response).to have_http_status(:forbidden)
  end

  it 'refuses native Retry before it resets a failed Ask message or enqueues a job', :aggregate_failures do
    request_ask.call(:post, path, payload)
    message = Message.find(response.parsed_body.fetch('message_id'))
    row = Umi::AskSend.find_by!(message_id: message.id)
    row.update!(state: 'failed', reason: 'provider_rejected', operation_key: nil)
    Messages::StatusUpdateService.new(message, 'failed', 'provider_rejected').perform
    operator = create(:user, account: account, role: :administrator)
    retry_path = "/api/v1/accounts/#{account.id}/conversations/#{message.conversation.display_id}/messages/#{message.id}/retry"
    allow(SendReplyJob).to receive(:perform_later)

    post retry_path, headers: operator.create_new_auth_token, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(message.reload).to have_attributes(status: 'failed', external_error: 'provider_rejected')
    expect(SendReplyJob).not_to have_received(:perform_later)
  end

  ['{{contact.name}}', '{% if true %}x{% endif %}'].each do |syntax|
    it "refuses Liquid syntax in both preview and submit for #{syntax}" do
      approval = payload.merge(body: "Hello #{syntax}")
      request_ask.call(:post, path, approval.merge(dry_run: true))
      expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'text_check')
      request_ask.call(:post, path, approval)
      expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'text_check')
    end
  end

  it 'previews and refuses Shopify links without building messages, touching Redis or enqueuing delivery', :aggregate_failures do
    payload
    bridge
    allow($alfred).to receive(:with).and_call_original # rubocop:disable Style/GlobalVars
    allow(Umi::Shopify::OrderLinkTokenService).to receive(:mint).and_call_original
    allow(SendReplyJob).to receive(:perform_later)
    expect do
      request_ask.call(:post, path, payload.merge(dry_run: true))
      expect(response.parsed_body['state']).to eq('preview')
      %w[https://umi.store/products/dress http://example.org/path].each do |url|
        request_ask.call(:post, path, payload.merge(dry_run: true, body: "Look at #{url}"))
        expect(response.parsed_body['reason']).to eq('store_url')
      end
    end.not_to change(Umi::AskSend, :count)
    expect do
      request_ask.call(:post, path, payload.merge(body: 'Look at https://umi.store/'))
    end.not_to change(Message, :count)
    expect(response.parsed_body['reason']).to eq('store_url')
    expect(Umi::Shopify::OrderLinkTokenService).not_to have_received(:mint)
    expect($alfred).not_to have_received(:with) # rubocop:disable Style/GlobalVars
    expect(SendReplyJob).not_to have_received(:perform_later)
  end

  it 'binds a message to the first approved fingerprint and refuses to replace it', :aggregate_failures do
    expect { request_ask.call(:post, path, payload) }.to change(Message, :count).by(1)
    first = response.parsed_body
    expect(first).to include('state' => 'pending', 'content_sha256' => Digest::SHA256.hexdigest(payload[:body]))
    expect(Message.find(first.fetch('message_id')).content).to eq(payload[:body])

    expect { request_ask.call(:post, path, payload) }.not_to change(Message, :count)
    expect(response.parsed_body).to eq(first)
    request_ask.call(:post, path, payload.merge(body: 'Different text.'))
    expect(response.parsed_body['reason']).to eq('fingerprint_mismatch')
  end

  it 'fences a missing reference while sending is off and keeps it fenced after enabling', :aggregate_failures do
    with_modified_env('UMI_SHUMABIT_ASK_SEND_INBOX_IDS' => '') do
      request_ask.call(:get, "#{path}/#{go_ref}")
      expect(response).to have_http_status(:not_found)
      request_ask.call(:post, "#{path}/#{go_ref}/fence")
      expect(response.parsed_body['state']).to eq('fenced')
    end
    expect { request_ask.call(:post, path, payload) }.not_to change(Message, :count)
    expect(response.parsed_body['state']).to eq('fenced')
  end

  it 'persists the cap refusal across a window boundary and counts messages only', :aggregate_failures do
    with_modified_env('UMI_SHUMABIT_ASK_SEND_HOURLY_CAP' => '1') do
      request_ask.call(:post, path, payload)
      expect(response.parsed_body['state']).to eq('pending')
      second = payload.merge(go_ref: 'ask:Example2')
      request_ask.call(:post, path, second)
      expect(response.parsed_body['reason']).to eq('hourly_cap')
      travel 61.minutes do
        request_ask.call(:post, path, second)
        expect(response.parsed_body['reason']).to eq('hourly_cap')
        request_ask.call(:post, path, payload)
        expect(response.parsed_body['state']).to eq('pending')
      end
    end
  end

  it 'shows the first durable refusal even after the sending gate is restored', :aggregate_failures do
    with_modified_env('UMI_BRIDGE_PUBLIC_SEND_GUARD' => 'false') do
      request_ask.call(:post, path, payload)
      expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'sending_disabled')
    end
    expect { request_ask.call(:post, path, payload) }.not_to change(Message, :count)
    expect(response.parsed_body['reason']).to eq('sending_disabled')
  end

  it 'checks the current email tail and refuses a new thread while an email thread is open', :aggregate_failures do
    conversation = create(:conversation, account: account, inbox: inbox, contact: contact)
    tail = create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, sender: contact)
    request_ask.call(:post, path, payload)
    expect(response.parsed_body['reason']).to eq('email_thread_exists')

    reply = payload.merge(go_ref: 'ask:EmailReply', kind: 'email_reply', subject: 'Re: Your order',
                          target: target.merge(conversation_id: conversation.id), anchor: { tail_message_id: tail.id })
    request_ask.call(:post, path, reply)
    expect(response.parsed_body['state']).to eq('pending')
    request_ask.call(:post, path, reply.merge(go_ref: 'ask:EmailAgain'))
    expect(response.parsed_body['reason']).to eq('already_used')
    request_ask.call(:post, path, reply.merge(go_ref: 'ask:StaleTail', anchor: { tail_message_id: tail.id - 1 }))
    expect(response.parsed_body['state']).to eq('refused')
  end

  it 'reconciles proof inside 48 hours with deletion and no customer text or address', :aggregate_failures do
    request_ask.call(:post, path, payload)
    row = Umi::AskSend.find_by!(go_ref: go_ref)
    row.update!(state: 'sent', sent_at: Time.current, proof: { type: 'smtp_returned' })
    Message.find(row.message_id).update!(content: 'Deleted', content_attributes: { deleted: true })
    Umi::AskSend.create!(account_id: account.id, go_ref: 'ask:Old', state: 'sent', sent_at: 49.hours.ago)
    with_modified_env('UMI_SHUMABIT_ASK_SEND_INBOX_IDS' => '') do
      request_ask.call(:get, "#{path}?since=#{3.days.ago.utc.iso8601}")
    end
    expect(response).to have_http_status(:ok)
    receipt = response.parsed_body.fetch('sends').sole
    expect(receipt).to include('go_ref' => go_ref, 'deleted' => true, 'message_id' => row.message_id, 'content_sha256' => row.content_sha256)
    expect(receipt.keys & %w[recipient subject body content proof]).to be_empty
  end

  context 'with an unnumbered draft' do
    let(:inbox) do
      stub_request(:post, %r{graph.facebook.com/[^/]+/me/subscribed_apps})
      channel = create(:channel_facebook_page, account: account, inbox: nil)
      create(:inbox, account: account, channel: channel)
    end
    let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
    let(:member) { create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming) }
    let(:marker) do
      { 'contract' => 'assist-v1', 'policy_version' => 'draft-v1', 'row_key' => "#{account.id}:#{member.id}",
        'source_message_id' => member.id, 'covered_message_ids' => [member.id], 'eligible_after' => 0,
        'seen_digest' => Umi::ShumabitReply::Evidence.seen_digest([member.id]), 'outcome' => 'reply',
        'reply' => 'The draft answer.', 'staff' => nil, 'safety_flag' => 'none' }
    end
    let(:draft) do
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                       content: 'Staff only: The draft answer.', content_attributes: { shumabit_bridge: true, shumabit_draft: marker })
    end
    let(:reply_payload) do
      anchor = { draft_note_id: draft.id, note_sha256: Digest::SHA256.hexdigest(draft.content),
                 marker_sha256: Digest::SHA256.hexdigest(Umi::Shumabit::SelectionOptions.canonical_json(marker)),
                 member_sha256: { member.id.to_s => Digest::SHA256.hexdigest(member.content) } }
      { go_ref: go_ref, kind: 'reply', target: target.merge(conversation_id: conversation.id), anchor: anchor,
        recipient: conversation.contact_inbox.source_id, body: 'The approved answer.' }
    end

    it 'previews against cold Meta configuration without writing to SQL, Redis or a queue', :aggregate_failures do
      data = reply_payload
      allow($alfred).to receive(:with).and_call_original # rubocop:disable Style/GlobalVars
      allow(SendReplyJob).to receive(:perform_later)
      with_modified_env('ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT' => 'true') do
        expect { request_ask.call(:post, path, data.merge(dry_run: true)) }
          .not_to(change { [Umi::AskSend.count, Message.count, InstallationConfig.count] })
      end
      expect(response.parsed_body).to include('state' => 'preview')
      expect($alfred).not_to have_received(:with) # rubocop:disable Style/GlobalVars
      expect(SendReplyJob).not_to have_received(:perform_later)
    end

    it 'accepts unnumbered drafts and rejects a second Ask for the same note', :aggregate_failures do
      request_ask.call(:post, path, reply_payload)
      expect(response.parsed_body['state']).to eq('pending')
      request_ask.call(:post, path, reply_payload.merge(go_ref: 'ask:More'))
      expect(response.parsed_body['reason']).to eq('already_used')
    end

    %w[_x_ ~x~ ~~x~~].each do |text|
      it "refuses Messenger client formatting for #{text}" do
        request_ask.call(:post, path, reply_payload.merge(dry_run: true, body: text))
        expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'rendered_text_changed')
      end
    end

    it 'refuses changed member bytes and a Markdown rendering mismatch', :aggregate_failures do
      data = reply_payload
      request_ask.call(:post, path, data.merge(dry_run: true, body: '**The approved answer.**'))
      expect(response.parsed_body['reason']).to eq('rendered_text_changed')
      member.update!(content: 'A different question.')
      request_ask.call(:post, path, data)
      expect(response.parsed_body['reason']).to eq('member_changed')
    end

    context 'with the WebWidget inbox' do
      let(:inbox) { create(:inbox, id: 1, account: account, enable_auto_assignment: false) }

      it 'requires the widget inbox to be explicitly enabled' do
        data = reply_payload
        with_modified_env('UMI_SHUMABIT_ASK_SEND_INBOX_IDS' => '2') do
          expect { request_ask.call(:post, path, data) }.not_to change(Message, :count)
          expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'inbox_disabled')
        end
      end

      it 'previews plain text without saving a message or receipt', :aggregate_failures do
        data = reply_payload
        expect { request_ask.call(:post, path, data.merge(dry_run: true)) }.not_to(change { [Message.count, Umi::AskSend.count] })
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to eq('state' => 'preview', 'content_sha256' => Digest::SHA256.hexdigest(data[:body]))
      end

      it 'preserves the plain-text and length guards', :aggregate_failures do
        request_ask.call(:post, path, reply_payload.merge(dry_run: true, body: '**Formatted text**'))
        expect(response.parsed_body['reason']).to eq('rendered_text_changed')
        request_ask.call(:post, path, reply_payload.merge(dry_run: true, body: 'a' * 10_000))
        expect(response.parsed_body['state']).to eq('preview')
        request_ask.call(:post, path, reply_payload.merge(dry_run: true, body: 'a' * 10_001))
        expect(response.parsed_body['reason']).to eq('too_long')
      end

      it 'saves a single public reply and returns the saved proof on replay, fence and readback', :aggregate_failures do
        data = reply_payload.merge(dry_run: false)
        expect { request_ask.call(:post, path, data) }.to change(Message, :count).by(1)
        expect(response).to have_http_status(:ok)
        receipt = response.parsed_body
        expect(receipt).to include('state' => 'sent', 'proof' => { 'type' => 'web_widget_saved' }, 'sent_at' => be_present)
        message = Message.find(receipt.fetch('message_id'))
        expect(message).to have_attributes(content: data[:body], message_type: 'outgoing', private: false, sender: bridge,
                                           conversation: conversation, inbox: inbox)

        expect { request_ask.call(:post, path, data) }.not_to change(Message, :count)
        expect(response.parsed_body).to eq(receipt)
        expect { request_ask.call(:post, path, data.merge(go_ref: 'ask:More')) }.not_to change(Message, :count)
        expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'already_used')

        request_ask.call(:post, "#{path}/#{go_ref}/fence")
        expect(response.parsed_body).to eq(receipt)
        request_ask.call(:get, "#{path}/#{go_ref}")
        expect(response.parsed_body).to eq(receipt)
        request_ask.call(:get, "#{path}?since=#{1.hour.ago.utc.iso8601}")
        expect(response.parsed_body.fetch('sends')).to eq([receipt.merge('deleted' => false)])
      end

      it 'runs native email continuity for the saved message and keeps its ledger proof', :aggregate_failures do
        inbox.channel.update!(continuity_via_email: true)
        request_ask.call(:post, path, reply_payload)
        receipt = response.parsed_body
        message_id = receipt.fetch('message_id')

        expect(SendReplyJob).to have_been_enqueued.with(message_id).exactly(:once)
        expect do
          2.times { SendReplyJob.perform_now(message_id) }
        end.to have_enqueued_job(ConversationReplyEmailJob).with(conversation.id, message_id).exactly(:once)
        request_ask.call(:get, "#{path}/#{go_ref}")
        expect(response.parsed_body).to eq(receipt)
      end

      it 'keeps the approved draft used even if the message status changes to failed', :aggregate_failures do
        data = reply_payload
        request_ask.call(:post, path, data)
        receipt = response.parsed_body
        Message.find(receipt.fetch('message_id')).update!(status: 'failed', external_error: 'notification_failed')

        request_ask.call(:get, "#{path}/#{go_ref}")
        expect(response.parsed_body).to eq(receipt)
        expect { request_ask.call(:post, path, data.merge(go_ref: 'ask:More')) }.not_to change(Message, :count)
        expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'already_used')
      end

      it 'refuses a recruitment conversation' do
        data = reply_payload
        conversation.update!(label_list: ['recruitment'])
        request_ask.call(:post, path, data)
        expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'recruitment')
      end

      it 'refuses a closed conversation' do
        data = reply_payload
        conversation.resolved!
        request_ask.call(:post, path, data)
        expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'conversation_closed')
      end

      it 'refuses a blocked contact' do
        data = reply_payload
        contact.update!(blocked: true)
        request_ask.call(:post, path, data)
        expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'contact_unavailable')
      end

      it 'refuses a changed draft' do
        data = reply_payload
        draft.update!(content: 'Staff only: Edited draft.')
        request_ask.call(:post, path, data)
        expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'target_changed')
      end

      it 'counts a saved widget message toward the hourly cap' do
        with_modified_env('UMI_SHUMABIT_ASK_SEND_HOURLY_CAP' => '1') do
          request_ask.call(:post, path, reply_payload)
          expect { request_ask.call(:post, path, reply_payload.merge(go_ref: 'ask:More')) }.not_to change(Message, :count)
          expect(response.parsed_body).to include('state' => 'refused', 'reason' => 'hourly_cap')
        end
      end
    end
  end
end
