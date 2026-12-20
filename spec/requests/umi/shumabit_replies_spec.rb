# frozen_string_literal: true

require 'rails_helper'

# Columns are written directly to simulate changes the native paths cannot make, such as an edited approval.
# rubocop:disable Rails/SkipsModelValidations

# The drafted reply goes out only through Chatwoot, as the operator who approved it, after every check passes again
# under the locks. The bridge user may only ask; it never supplies text Chatwoot did not approve.
RSpec.describe 'Numbered Shumabit replies', type: :request do
  include_context 'with a numbered Shumabit draft'

  let(:approval_text) { '1' }
  let(:body) do
    { source_message_id: approval.id, selection: { source_message_id: approval.id, option: 1 }, content: reply,
      sha256: Digest::SHA256.hexdigest(reply) }
  end
  let(:claim) { -> { post steps_path, params: { source_message_id: approval.id, action: 'claim', option: 1 }, headers: bridge_headers, as: :json } }
  let(:send_reply) { ->(params = body) { post replies_path, params: params, headers: bridge_headers, as: :json } }
  let(:public_rows) { -> { conversation.messages.where(private: false, message_type: :outgoing) } }
  # The number of messages it created, the HTTP status, the body status and reason, and the deliveries it enqueued.
  let(:attempt) do
    lambda do |params = nil|
      approval
      enqueued = []
      allow(SendReplyJob).to receive(:perform_later) { |id| enqueued << id }
      before = Message.count
      send_reply.call(params || body)
      [Message.count - before, response.status, response.parsed_body.values_at('status', 'reason'), enqueued]
    end
  end

  it 'creates one reply from the approving operator and marks the step done in the same write', :aggregate_failures do
    claim.call
    send_reply.call
    expect(response).to have_http_status(:ok)
    message = public_rows.call.sole
    expect(response.parsed_body).to eq('status' => 'created', 'message_id' => message.id, 'text' => 'Reply created.')
    expect(message).to have_attributes(account_id: account.id, inbox_id: inbox.id, sender: staff, content: reply, status: 'sent')
    expect(message.content_attributes['umi_shumabit_reply']).to eq(
      'version' => 1, 'source_id' => approval.id, 'draft_note_id' => draft.id, 'option' => 1,
      'approved_sha256' => Digest::SHA256.hexdigest(reply), 'persisted_sha256' => Digest::SHA256.hexdigest(reply)
    )
    expect(approval.reload.content_attributes.dig('umi_selection', 'steps',
                                                  '1')).to eq('state' => 'done', 'result' => { 'message_ids' => [message.id] })
    expect(SendReplyJob).to have_received(:perform_later).with(message.id)
    expect(conversation.reload.first_reply_created_at).to be_present
    expect(message.send(:human_response?)).to be(true)
  end

  it 'refuses to bind an automatic draft in a resolved conversation' do
    conversation.resolved!
    claim.call
    expect(approval.reload.content_attributes['umi_selection_binding']).to eq('invalid' => 'stale_target')
    expect(response.parsed_body['reason']).to eq('stale_target')
  end

  context 'with a staff-initiated draft after an answered question' do
    let(:answer) { create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, message_type: :outgoing) }
    let(:mention) do
      Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                         content: '@shumabit Please follow up')
      end
    end
    let(:options) { super().merge('tail_message_id' => answer.id) }
    let(:marker) do
      super().merge('staff_initiated' => true, 'covered_message_ids' => [], 'source_message_id' => mention.id,
                    'row_key' => "#{account.id}:#{mention.id}")
    end

    before do
      answer
      conversation.resolved!
    end

    it 'binds a bare 1 to the second standalone draft and sends only its reply' do
      draft
      second_request = Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                         content: '@shumabit Ask about the size instead')
      end
      text = 'What size would you like?'
      sha = Digest::SHA256.hexdigest(text)
      second_marker = marker.merge('source_message_id' => second_request.id, 'row_key' => "#{account.id}:#{second_request.id}",
                                   'reply' => text, 'options' => options.merge('items' => [items.first.merge('sha256' => sha), *items.drop(1)]))
      second = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                                content: draft_content.sub(reply, text),
                                content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => second_marker })

      claim.call
      expect(approval.reload.content_attributes.dig('umi_selection_binding', 'draft_note_id')).to eq(second.id)
      expect(response.parsed_body).to include('draft_note_id' => second.id, 'kind' => 'reply')
      send_reply.call(body.merge(content: text, sha256: sha))
      expect(response.parsed_body['status']).to eq('created')
      expect(public_rows.call.where.not(id: answer.id).sole.content).to eq(text)
      expect(draft.reload.content_attributes['umi_selection_source_id']).to be_nil
    end

    it 'still treats an unused automatic draft as a competitor' do
      automatic = marker.except('staff_initiated').merge(
        'source_message_id' => incoming.id, 'row_key' => "#{account.id}:#{incoming.id}", 'covered_message_ids' => [incoming.id]
      )
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                       content: draft_content, content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => automatic })
      claim.call
      expect(response.parsed_body['reason']).to eq('ambiguous_target')
    end

    {
      'missing' => ->(note) { note.delete },
      'deleted' => ->(note) { note.update!(content_attributes: note.content_attributes.merge('deleted' => true)) },
      'unsigned' => ->(note) { note.update!(content_attributes: {}) },
      'spoofed' => ->(note) { note.update_columns(content_attributes: { Umi::SignedInNoteProvenance::KEY => note.sender_id + 1 }) },
      'later than the draft' => ->(note) { note.update_columns(created_at: 1.minute.from_now) }
    }.each do |condition, invalidate|
      it "refuses to bind a draft when the source note is #{condition}" do
        draft
        invalidate.call(mention)
        expect(approval.reload.content_attributes['umi_selection_binding']).to eq('invalid' => 'no_target')
      end

      it "holds a claimed reply when its source note is #{condition}" do
        claim.call
        expect(response).to have_http_status(:ok), response.body
        invalidate.call(mention)
        expect(attempt.call).to eq([0, 422, %w[held target_changed], []])
        expect(conversation.reload).to be_resolved
      end
    end

    it 'refuses even a signed-in note from the bridge user' do
      mention.update_columns(sender_id: bridge.id, content_attributes: { Umi::SignedInNoteProvenance::KEY => bridge.id })
      expect(approval.reload.content_attributes['umi_selection_binding']).to eq('invalid' => 'no_target')
    end

    it 'keeps the chat resolved through claim and opens it only when the approved reply is created' do
      claim.call
      expect(response).to have_http_status(:ok), response.body
      expect(approval.reload.content_attributes.dig('umi_selection_binding', 'draft_note_id')).to eq(draft.id)
      expect(conversation.reload).to be_resolved
      send_reply.call
      expect(response.parsed_body['status']).to eq('created')
      expect(conversation.reload).to be_open
      expect(public_rows.call.find(response.parsed_body['message_id'])).to have_attributes(sender: staff, content: reply)
      expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '1', 'state')).to eq('done')
    end

    it 'uses the status under lock if the conversation is resolved while the reply request is starting' do
      conversation.open!
      claim.call
      allow(Contact).to receive(:lock).and_wrap_original do |original, *args|
        Conversation.where(id: conversation.id).update_all(status: :resolved)
        original.call(*args)
      end
      send_reply.call
      expect(response.parsed_body['status']).to eq('created')
      expect(conversation.reload).to be_open
    end

    it 'permanently refuses a draft when a customer writes before approval' do
      draft
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming)
      claim.call
      expect(approval.reload.content_attributes['umi_selection_binding']).to eq('invalid' => 'customer_wrote')
      expect(response.parsed_body['reason']).to eq('customer_wrote')
    end

    it 'checks the seen digest again after claim even with no covered messages' do
      claim.call
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming)
      expect(attempt.call).to eq([0, 422, %w[held customer_wrote], []])
    end

    it 'leaves the chat resolved outside the WhatsApp window' do
      incoming.update_columns(created_at: 25.hours.ago)
      claim.call
      expect(attempt.call).to eq([0, 422, %w[held window_closed], []])
      expect(conversation.reload).to be_resolved
    end

    context 'with a needs_staff action and no eligible customer messages' do
      let(:items) { super().drop(1) }
      let(:marker) do
        super().except('reply').merge('outcome' => 'needs_staff', 'eligible_after' => incoming.created_at.to_i,
                                      'seen_digest' => Umi::ShumabitReply::Evidence.seen_digest([]))
      end
      let(:draft_content) { "#{head}\n\n#{Umi::Shumabit::SelectionOptions.render_options(options)}" }

      it 'claims the command without reopening the chat' do
        claim.call
        expect(response.parsed_body).to include('kind' => 'send-product', 'draft_note_id' => draft.id)
        expect(conversation.reload).to be_resolved
      end
    end

    context 'when a rewritten store link fits in characters but exceeds the UTF-16 limit' do
      let(:reply) { "https://umi.store/products/top #{'😀' * 60}#{'a' * (4096 - 31 - 120)}" }

      it 'reopens the chat and sends the original approved reply without attribution' do
        claim.call
        send_reply.call
        expect(response).to have_http_status(:ok)
        expect(public_rows.call.where.not(id: answer.id).sole.content).to eq(reply)
        expect(conversation.reload).to be_open
        expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '1', 'state')).to eq('done')
      end
    end
  end

  # The operator queue reads in a repeatable-read snapshot, so these examples run in one such transaction and roll it
  # back instead of using the test transaction.
  describe 'in the operator queue' do
    self.use_transactional_tests = false

    around do |example|
      ApplicationRecord.transaction(isolation: :repeatable_read) do
        with_modified_env UMI_FUNNEL_ACCOUNT_IDS: account.id.to_s, UMI_FUNNEL_STARTED_AT: '2026-01-01T00:00:00Z',
                          UMI_FUNNEL_CLASSIFIER_MODE: 'off', UMI_FUNNEL_CLASSIFIER_INBOX_IDS: inbox.id.to_s do
          example.run
        end
        raise ActiveRecord::Rollback
      end
    end

    # Rows the database or commit callbacks complete are read back, since no commit happens in this transaction.
    let(:inbox) { Inbox.find_by!(channel: channel) }

    before { conversation.reload }

    it 'counts the numbered reply as a successful human reply by the approving operator' do
      claim.call
      expect(response).to have_http_status(:ok), response.body
      send_reply.call
      expect(response).to have_http_status(:ok), response.body
      message = public_rows.call.sole
      queue = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: 1.day.ago, as_of: 1.minute.from_now)
      row = queue.show(conversation.display_id).dig(:conversation, :messages).find { |item| item[:id] == message.id }
      expect(row).to include(direction: 'outgoing', private: false, delivery_status: 'sent', human: true, content: reply)
    end
  end

  context 'with a store link in the reply' do
    let(:reply) { 'See https://umi.store/products/top for sizes.' }

    it 'records the persisted digest next to the approved one when the link is rewritten' do
      allow(Umi::Shopify::OrderLinkTokenService).to receive(:mint).and_return('token')
      claim.call
      send_reply.call
      expect(response).to have_http_status(:ok)
      message = public_rows.call.sole
      expect(message.content).to eq('See https://umi.store/products/top?umi_cw=token for sizes.')
      expect(message.content_attributes['umi_shumabit_reply']).to include('approved_sha256' => Digest::SHA256.hexdigest(reply),
                                                                          'persisted_sha256' => Digest::SHA256.hexdigest(message.content))
    end
  end

  it 'holds an unclaimed step and a step of another kind' do
    expect(attempt.call).to eq([0, 422, %w[held not_claimed], []])
    claim.call
    post steps_path, params: { source_message_id: approval.id, action: 'close' }, headers: bridge_headers, as: :json
    expect(attempt.call).to eq([0, 422, %w[held not_claimed], []])
  end

  describe 'with a claimed step' do
    before { claim.call }

    it 'holds an edited approval, a broken binding, a changed target and a newer draft' do
      approval.update_columns(content: '1 ')
      expect(attempt.call).to eq([0, 422, %w[held source_changed], []])
      approval.update_columns(content: '1')

      binding = approval.reload.content_attributes['umi_selection_binding']
      %w[no_target ambiguous_target stale_target].each do |reason|
        approval.update_columns(content_attributes: approval.reload.content_attributes.merge('umi_selection_binding' => { 'invalid' => reason }))
        expect(attempt.call).to eq([0, 422, ['held', reason], []])
      end
      approval.update_columns(content_attributes: approval.reload.content_attributes.merge('umi_selection_binding' => binding))

      draft.update_columns(content: "#{draft.content}.")
      expect(attempt.call).to eq([0, 422, %w[held target_changed], []])
      draft.update_columns(content: draft_content)

      create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                       content: 'Newer', content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => marker.except('options') })
      expect(attempt.call).to eq([0, 422, %w[held superseded], []])
    end

    it 'holds a new customer message, a deleted member and a changed tail' do
      extra = create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming)
      expect(attempt.call).to eq([0, 422, %w[held customer_wrote], []])
      extra.delete

      incoming.update_columns(content_attributes: { 'deleted' => true })
      expect(attempt.call).to eq([0, 422, %w[held member_deleted], []])
      incoming.update_columns(content_attributes: {})

      create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, message_type: :outgoing)
      expect(attempt.call).to eq([0, 422, %w[held conversation_changed], []])
    end

    it 'holds a conversation outside the canary list and a text that differs from the approved reply' do
      with_modified_env(UMI_SHUMABIT_SELECTION_CONVERSATION_IDS: (conversation.display_id + 1).to_s) do
        expect(attempt.call).to eq([0, 422, %w[held inactive], []])
      end
      [body.merge(content: "#{reply} "), body.merge(sha256: Digest::SHA256.hexdigest("#{reply} ")),
       body.merge(content: "#{reply} ", sha256: Digest::SHA256.hexdigest("#{reply} "))].each do |params|
        expect(attempt.call(params)).to eq([0, 422, %w[held digest_mismatch], []]), params.inspect
      end
    end

    it 'holds a closed messaging window' do
      incoming.update_columns(created_at: 25.hours.ago)
      expect(attempt.call).to eq([0, 422, %w[held window_closed], []])
    end

    it 'refuses another account, an unlisted inbox and an email inbox before anything else' do
      expect(SendReplyJob).not_to receive(:perform_later)
      [{ UMI_COMMERCE_ACCOUNT_ID: (account.id + 1).to_s }, { UMI_SHUMABIT_REPLY_INBOX_IDS: '' }, { UMI_SHUMABIT_SELECTION_INBOX_IDS: '' },
       { UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false' }].each do |env|
        with_modified_env(**env) { send_reply.call }
        expect(response).to have_http_status(:forbidden), env.inspect
      end
      email = create(:channel_email, account: account)
      conversation.update_columns(inbox_id: email.inbox.id)
      with_modified_env(UMI_SHUMABIT_REPLY_INBOX_IDS: email.inbox.id.to_s, UMI_SHUMABIT_SELECTION_INBOX_IDS: email.inbox.id.to_s) do
        send_reply.call
      end
      expect(response).to have_http_status(:forbidden)
      expect(public_rows.call).to be_empty
    end

    it 'refuses a selection naming another approval than the outer source' do
      send_reply.call(body.merge(selection: { source_message_id: approval.id + 1, option: 1 }))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['status']).to eq('rejected')
      expect(public_rows.call).to be_empty
    end
  end

  context 'with a reply the text check refuses' do
    let(:reply) { 'Type /send-product 123 to share it.' }

    it 'holds it' do
      claim.call
      expect(attempt.call).to eq([0, 422, %w[held text_check], []])
    end
  end

  context 'with a reply that only fits without order attribution' do
    let(:reply) { "https://umi.store/products/top #{'a' * (4096 - 31)}" }

    it 'sends the original approved reply' do
      claim.call
      send_reply.call
      expect(response).to have_http_status(:ok)
      expect(public_rows.call.sole.content).to eq(reply)
    end
  end

  describe 'readback' do
    let(:query) { { source_message_id: approval.id, selection: { source_message_id: approval.id, option: 1 } } }

    it 'answers a done step with its result ids only, also with the gates off, and sends nothing twice' do
      claim.call
      send_reply.call
      id = public_rows.call.sole.id
      with_modified_env(UMI_SHUMABIT_REPLY_INBOX_IDS: '', UMI_SHUMABIT_SELECTION_INBOX_IDS: '', UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false') do
        get replies_path, params: query, headers: bridge_headers
        expect(response.parsed_body).to eq('status' => 'done', 'result' => { 'message_ids' => [id] })
        send_reply.call
        expect(response.parsed_body).to eq('status' => 'done', 'result' => { 'message_ids' => [id] })
      end
      expect(public_rows.call.count).to eq(1)
    end

    it 'answers a claimed step only with the gates on and freshness intact' do
      claim.call
      get replies_path, params: query, headers: bridge_headers
      expect(response.parsed_body).to eq('status' => 'claimed')
      with_modified_env(UMI_SHUMABIT_REPLY_INBOX_IDS: '') { get replies_path, params: query, headers: bridge_headers }
      expect(response).to have_http_status(:forbidden)
    end

    context 'with a reply and a product card' do
      let(:approval_text) { '1+2' }

      it 'refuses the done readback of another kind' do
        claim.call
        send_reply.call
        get "/api/v1/accounts/#{account.id}/umi/shopify/conversations/#{conversation.display_id}/product_shares",
            params: query, headers: bridge_headers
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body['reason']).to eq('not_claimed')
      end
    end
  end
end
# rubocop:enable Rails/SkipsModelValidations
