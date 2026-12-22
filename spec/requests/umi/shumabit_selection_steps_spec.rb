# frozen_string_literal: true

require 'rails_helper'

# Columns are written directly to simulate state the native paths cannot produce, such as a tampered record.
# rubocop:disable Rails/SkipsModelValidations

# The bridge user claims, reads and closes numbered steps. Chatwoot admits the approval, uses the target bound when it
# was created, checks the options, their display and everything that could have changed since the draft, and refuses
# with a fixed reason. Nothing a caller reports is trusted.
RSpec.describe 'Numbered approval steps', type: :request do
  include_context 'with a numbered Shumabit draft'

  let(:claim) do
    lambda do |note = approval, option = 1, headers: bridge_headers|
      post steps_path, params: { source_message_id: note.id, action: 'claim', option: option }, headers: headers, as: :json
    end
  end
  let(:close) { ->(note = approval) { post steps_path, params: { source_message_id: note.id, action: 'close' }, headers: bridge_headers, as: :json } }
  let(:held_reason) { -> { response.parsed_body['reason'] } }
  let(:record) { -> { approval.reload.content_attributes['umi_selection'] } }

  it 'claims an option of a fresh approval once and returns what to run' do
    claim.call(approval, 1)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq('kind' => 'reply', 'command' => nil, 'sha256' => Digest::SHA256.hexdigest(reply),
                                       'draft_note_id' => draft.id)
    expect(record.call).to eq('version' => 1, 'draft_note_id' => draft.id, 'source_sha256' => Digest::SHA256.hexdigest(approval.content),
                              'options' => [1, 2], 'closed' => false, 'steps' => { '1' => { 'state' => 'claimed' } })
    expect(draft.reload.content_attributes['umi_selection_source_id']).to eq(approval.id)
    get steps_path, params: { source_message_id: approval.id }, headers: bridge_headers
    expect(response.parsed_body).to eq(record.call)
  end

  it 'answers only the bridge user of the commerce account' do
    create(:inbox_member, inbox: inbox, user: staff)
    claim.call(approval, 1, headers: staff.create_new_auth_token)
    expect(response).to have_http_status(:forbidden)
    with_modified_env(UMI_COMMERCE_ACCOUNT_ID: (account.id + 1).to_s) { claim.call }
    expect(response).to have_http_status(:forbidden)
    expect(record.call).to be_nil
  end

  describe 'admission of the approval' do
    it 'refuses unsigned, bridge-user, non-member, malformed and multi-line approvals' do
      unsigned = create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true,
                                  message_type: :outgoing, content: '1')
      outsider = create(:user)
      notes = [unsigned]
      [[bridge, '1'], [outsider, '1'], [staff, '1 please'], [staff, "1\n"], [staff, 'ok 1'], [staff, '1 2'], [staff, '0'],
       [staff, '7']].each do |sender, content|
        draft
        notes << Umi::SignedInNoteProvenance.signed_in_sender(sender.id) do
          create(:message, account: account, inbox: inbox, conversation: conversation, sender: sender, private: true,
                           message_type: :outgoing, content: content)
        end
      end
      notes.each do |note|
        claim.call(note)
        expect(response).to have_http_status(:unprocessable_entity), note.content.inspect
        expect(held_reason.call).to eq('source_changed').or(eq('no_target')), note.content.inspect
        note.delete
      end
      claim.call(approval)
      expect(response).to have_http_status(:ok)
    end

    it 'refuses an option the approval does not name' do
      claim.call(approval, 3)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(held_reason.call).to eq('invalid_selection')
    end
  end

  describe 'target checks' do
    let(:command) { ->(kind, text) { { 'kind' => kind, 'command' => text, 'sha256' => Digest::SHA256.hexdigest(text) } } }
    # Publishes the draft with this marker and its own rendered display, and binds the approval to exactly those bytes,
    # so only the options and display checks can hold it.
    let(:republish) do
      lambda do |draft_marker|
        reply_part = draft_marker['outcome'] == 'reply' ? "Reply to send:\n#{draft_marker['reply']}\n\n" : ''
        content = "#{head}\n\n#{reply_part}#{Umi::Shumabit::SelectionOptions.render_options(draft_marker['options'])}"
        draft.update_columns(content: content, content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => draft_marker })
        binding = { 'draft_note_id' => draft.id, 'note_sha256' => Digest::SHA256.hexdigest(content),
                    'marker_sha256' => Digest::SHA256.hexdigest(Umi::Shumabit::SelectionOptions.canonical_json(draft_marker)) }
        approval.update_columns(content_attributes: approval.content_attributes.merge('umi_selection_binding' => binding))
      end
    end

    [
      ['an extra options key', ->(spec) { spec.options.merge('extra' => true) }],
      ['a code key, which version 1 does not have', ->(spec) { spec.options.merge('code' => '482') }],
      ['a kind other than its parsed verb', lambda { |spec|
        spec.options.merge('items' => [spec.items.first, spec.command.call('draft-order-preview', '/send-product 1')])
      }],
      ['a gift card verb other than preview', lambda { |spec|
        spec.options.merge('items' => [spec.items.first, spec.command.call('gift-card-preview', "/gift-card paid\nbuyer: Test")])
      }]
    ].each do |name, change|
      it "holds a target with #{name}, even when its digests and display match" do
        approval
        republish.call(marker.merge('options' => change.call(self)))
        claim.call
        expect(response).to have_http_status(:unprocessable_entity)
        expect(held_reason.call).to eq('target_changed')
      end
    end

    it 'holds a target whose reply carries a reserved label, even when its digests and display match' do
      approval
      reserved = "Sure.\n1+2"
      reserved_options = options.merge('items' => [{ 'kind' => 'reply', 'sha256' => Digest::SHA256.hexdigest(reserved) }] + items.drop(1))
      republish.call(marker.merge('reply' => reserved, 'options' => reserved_options))
      claim.call
      expect(response).to have_http_status(:unprocessable_entity)
      expect(held_reason.call).to eq('target_changed')
    end

    it 'holds an approval bound while two drafts were open' do
      draft
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                       content: draft_content, content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => marker })
      expect(approval.content_attributes['umi_selection_binding']).to eq('invalid' => 'ambiguous_target')
      claim.call
      expect(response).to have_http_status(:unprocessable_entity)
      expect(held_reason.call).to eq('ambiguous_target')
    end

    it 'holds a display that differs from the options, or a reserved label in the head or the reply' do
      { 'display' => draft_content.sub('1+2', '1'), 'head' => draft_content.sub('Shumabit draft', 'Proposed actions'),
        'line' => draft_content.sub('Shumabit draft', "Shumabit draft\n 1+2 ") }.each do |name, content|
        draft.update_columns(content: content)
        note = Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
          create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                           content: '1')
        end
        claim.call(note)
        expect(held_reason.call).to eq('target_changed'), name
        note.delete
      end
    end

    it 'holds when the bound digests changed or a newer draft exists' do
      claim.call
      draft.update_columns(content: "#{draft.content} ")
      claim.call(approval, 2)
      expect(held_reason.call).to eq('target_changed')

      draft.update_columns(content: draft_content)
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                       content: 'Later draft', content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => marker.except('options') })
      claim.call(approval, 2)
      expect(held_reason.call).to eq('superseded')
    end
  end

  describe 'freshness' do
    %w[day night].each do |mode|
      context "with a #{mode} wait acknowledgement" do
        let(:approval_text) { '1' }
        let(:acknowledgement) do
          create(:message, account: account, inbox: inbox, conversation: conversation, sender: nil, message_type: :template,
                           content_attributes: { 'umi_customer_acknowledgement' => { 'mode' => mode, 'first_message_id' => incoming.id } })
        end

        it 'binds a bare approval after the acknowledgement follows the draft' do
          draft
          acknowledgement

          expect(approval.content_attributes['umi_selection_binding']).to include('draft_note_id' => draft.id)
        end

        it 'claims a bound reply after the acknowledgement follows the public tail' do
          approval
          acknowledgement
          claim.call

          expect(response).to have_http_status(:ok), response.body
          expect(record.call.dig('steps', '1', 'state')).to eq('claimed')
        end

        it 'keeps an earlier unused draft in the same turn across the acknowledgement' do
          draft
          acknowledgement
          create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                           content: draft_content, content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => marker })

          expect(approval.content_attributes['umi_selection_binding']).to eq('invalid' => 'ambiguous_target')
        end
      end
    end

    context 'with a collaboration reply' do
      let(:collaboration_reply) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :template,
                         content_attributes: { 'umi_customer_acknowledgement' => { 'segment' => 'collaboration_request',
                                                                                   'source_message_id' => incoming.id } })
      end

      it 'makes a preceding draft stale at binding' do
        draft
        collaboration_reply

        expect(approval.content_attributes['umi_selection_binding']).to eq('invalid' => 'stale_target')
      end

      it 'holds an existing approval at claim time' do
        approval
        collaboration_reply
        claim.call

        expect(held_reason.call).to eq('conversation_changed')
      end
    end

    it 'binds and claims across private staff notes and activity rows' do
      draft
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing)
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: nil, message_type: :activity)
      claim.call

      expect(approval.content_attributes['umi_selection_binding']).to include('draft_note_id' => draft.id)
      expect(response).to have_http_status(:ok), response.body
    end

    it 'holds a new customer message, a deleted member and a covered message that is not a customer message' do
      approval
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming, content: 'And L?')
      claim.call
      expect(held_reason.call).to eq('customer_wrote')

      Message.where(conversation: conversation, content: 'And L?').delete_all
      incoming.update!(content_attributes: { deleted: true })
      claim.call
      expect(held_reason.call).to eq('member_deleted')
    end

    it 'holds a covered id that is an outgoing or private message' do
      note = create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, message_type: :outgoing, private: true)
      covered = marker.merge('covered_message_ids' => [incoming.id, note.id].sort)
      draft.update_columns(content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => covered })
      fresh = Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                         content: '1')
      end
      claim.call(fresh)
      expect(held_reason.call).to eq('member_deleted')
    end

    it 'holds a public message after the tail, a changed contact, a redaction and a resolved conversation' do
      approval
      reply_row = create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, message_type: :outgoing)
      claim.call
      expect(held_reason.call).to eq('conversation_changed')
      reply_row.delete

      contact.update!(additional_attributes: { 'umi_profile_redacted' => true })
      claim.call
      expect(held_reason.call).to eq('conversation_changed')
      contact.update!(additional_attributes: {})

      conversation.update_columns(status: Conversation.statuses[:resolved])
      claim.call
      expect(held_reason.call).to eq('conversation_changed')
      conversation.update_columns(status: Conversation.statuses[:open])

      conversation.update_columns(contact_id: create(:contact, account: account).id)
      claim.call
      expect(held_reason.call).to eq('conversation_changed')
    end

    it 'holds when the conversation moves to another contact between the contact and conversation locks' do
      approval
      other = create(:contact, account: account)
      allow(Contact).to receive(:lock).and_wrap_original do |original, *args|
        scope = original.call(*args)
        Conversation.where(id: conversation.id).update_all(contact_id: other.id)
        scope
      end
      claim.call
      expect(held_reason.call).to eq('conversation_changed')
    end

    it "does not hold for this approval's own earlier result" do
      claim.call
      sent = create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, message_type: :outgoing)
      approval.update_columns(content_attributes: approval.content_attributes.merge(
        'umi_selection' => record.call.merge('steps' => { '1' => { 'state' => 'done', 'result' => { 'message_ids' => [sent.id] } } })
      ))
      claim.call(approval, 2)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include('kind' => 'send-product', 'command' => '/send-product 123')
    end
  end

  describe 'order and composition' do
    let(:commands) do
      { 'send-product' => '/send-product 123', 'back-in-stock' => '/back-in-stock 123 buyer@example.invalid',
        'draft-order-create' => '/draft-order 123:2 market=TH', 'draft-order-preview' => '/draft-order preview 123:2 market=TH',
        'payment-qr' => '/payment-qr draft:99' }
    end
    let(:note) do
      lambda do |text|
        draft
        Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
          create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                           content: text)
        end
      end
    end

    it 'runs steps in ascending order, once each, and refuses after close' do
      approval = note.call('2+1')
      claim.call(approval, 2)
      expect(held_reason.call).to eq('out_of_order')
      claim.call(approval, 1)
      expect(response).to have_http_status(:ok)
      claim.call(approval, 1)
      expect(held_reason.call).to eq('already_claimed')
      close.call(approval)
      claim.call(approval, 2)
      expect(held_reason.call).to eq('closed')
    end

    # Options: 1 reply, 2 product card, 3 restock alert, 4 draft create, 5 draft preview, 6 payment QR.
    it 'holds a whole approval whose options cannot run together' do
      ['1+1', '3+5', '3+4', '4+5', '4+6', '2+3+6'].each do |text|
        approval = note.call(text)
        claim.call(approval, Umi::Shumabit::Approval.parse(text).options.min)
        expect(held_reason.call).to eq('invalid_selection'), text
        approval.delete
      end
      ['1+2+4', '2+6', '1+3'].each do |text|
        approval = note.call(text)
        claim.call(approval, Umi::Shumabit::Approval.parse(text).options.min)
        expect(response).to have_http_status(:ok), text
        approval.delete
        draft.update_columns(content_attributes: draft.reload.content_attributes.except('umi_selection_source_id'))
      end
    end

    it 'refuses a second approval of the same draft' do
      claim.call
      second = Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                         content: '1')
      end
      expect(second.content_attributes['umi_selection_binding']).to eq('invalid' => 'stale_target')
      claim.call(second)
      expect(held_reason.call).to eq('stale_target')
    end
  end

  describe 'gates' do
    it 'holds claims as inactive once a gate is off, and never binds while it is off' do
      approval
      { UMI_SHUMABIT_SELECTION_INBOX_IDS: '', UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false',
        UMI_SHUMABIT_SELECTION_CONVERSATION_IDS: (conversation.display_id + 1).to_s, UMI_SHUMABIT_REPLY_INBOX_IDS: '' }.each do |name, value|
        with_modified_env(name => value) { claim.call }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(held_reason.call).to eq('inactive'), name.to_s
      end
      with_modified_env(UMI_SHUMABIT_SELECTION_CONVERSATION_IDS: conversation.display_id.to_s) { claim.call }
      expect(response).to have_http_status(:ok)
    end

    it 'holds commerce kinds outside a commerce inbox' do
      approval
      claim.call
      with_modified_env(UMI_COMMERCE_CLOUD_INBOX_ID: (inbox.id + 1).to_s) { claim.call(approval, 2) }
      expect(held_reason.call).to eq('inactive')
    end
  end

  describe 'close' do
    it 'closes claimed steps, keeps done ones and returns the same record again, with the gates off' do
      claim.call
      approval.update_columns(content_attributes: approval.content_attributes.merge(
        'umi_selection' => record.call.merge('steps' => { '1' => { 'state' => 'done', 'result' => { 'message_ids' => [1] } } })
      ))
      claim.call(approval, 2)
      with_modified_env(UMI_SHUMABIT_SELECTION_INBOX_IDS: '', UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false') do
        2.times { close.call }
      end
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include('closed' => true, 'steps' => { '1' => { 'state' => 'done', 'result' => { 'message_ids' => [1] } },
                                                                             '2' => { 'state' => 'closed' } })
      expect(response.parsed_body).to eq(record.call)
    end

    it 'writes a closed tombstone before any claim, so the approval can never be claimed later' do
      close.call
      expect(response.parsed_body).to eq('closed' => true, 'steps' => {})
      claim.call
      expect(held_reason.call).to eq('closed')
    end

    it 'closes after the approval or the target was deleted' do
      approval
      draft.update!(content: 'deleted', content_attributes: { deleted: true })
      close.call
      expect(response).to have_http_status(:ok)
      approval.update!(content: 'deleted', content_attributes: { deleted: true })
      expect(approval.reload.content_attributes).to include('umi_selection' => { 'closed' => true, 'steps' => {} })
      close.call
      expect(response.parsed_body).to eq('closed' => true, 'steps' => {})
    end

    it 'answers not_claimable for a missing note or one with neither a record nor a valid binding' do
      plain = create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing)
      close.call(plain)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq('status' => 'not_claimable')
      post steps_path, params: { source_message_id: 999_999_999, action: 'close' }, headers: bridge_headers, as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq('status' => 'not_claimable')
    end
  end
end
# rubocop:enable Rails/SkipsModelValidations
