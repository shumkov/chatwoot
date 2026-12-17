# frozen_string_literal: true

require 'rails_helper'

# Columns are written directly to simulate state the native paths cannot produce, such as a tampered record.
# rubocop:disable Rails/SkipsModelValidations

RSpec.describe Umi::SelectionReservedAttributes, type: :request do
  include_context 'with a numbered Shumabit draft'

  let(:keys) { %w[umi_selection_binding umi_selection umi_selection_source_id umi_shumabit_reply] }
  let(:forged) { keys.index_with { |key| { 'planted' => key } } }
  let(:claim) { ->(note, option = 1) { Umi::Shumabit::Selection.new(conversation, note.id).claim!(option) } }
  let(:staff_note) do
    lambda do |content, **attributes|
      Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                         content: content, content_attributes: attributes)
      end
    end
  end

  describe 'reserved keys' do
    it 'drops every reserved key a client supplies on create, through the messages API too' do
      message = create(:message, account: account, inbox: inbox, conversation: conversation, content_attributes: forged.merge('kept' => 1))
      expect(message.reload.content_attributes.keys).to eq(['kept'])

      create(:inbox_member, inbox: inbox, user: staff)
      post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages",
           params: { content: 'note', private: true, content_attributes: forged }, headers: staff.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)
      expect(Message.find(response.parsed_body['id']).content_attributes.keys & keys).to be_empty
    end

    it 'keeps the previous values on update, whatever the update supplies' do
      claim.call(approval)
      record = approval.reload.content_attributes.slice('umi_selection_binding', 'umi_selection')
      approval.update!(content_attributes: forged)
      expect(approval.reload.content_attributes).to eq(record)
      draft.update!(content_attributes: draft.reload.content_attributes.except('umi_selection_source_id'))
      expect(draft.reload.content_attributes['umi_selection_source_id']).to eq(approval.id)
    end

    it 'keeps the numbered reply marker through a native retry and clears every other attribute' do
      marker = { 'version' => 1, 'source_id' => approval.id, 'draft_note_id' => draft.id, 'option' => 1, 'approved_sha256' => 'a' * 64 }
      reply = described_class.write do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, message_type: :outgoing, status: :failed,
                         content_attributes: { 'umi_shumabit_reply' => marker, 'external_error' => 'failed' })
      end
      create(:inbox_member, inbox: inbox, user: staff)
      post "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages/#{reply.id}/retry",
           headers: staff.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)
      expect(reply.reload.content_attributes).to eq('umi_shumabit_reply' => marker)
    end
  end

  describe 'binding at approval creation' do
    let(:bridge_note) do
      lambda do |note_marker = marker, **attributes|
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                         content: draft_content,
                         content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => note_marker }.merge(attributes))
      end
    end
    # The binding a bare `1` gets now; the note is removed again so it never counts as an earlier approval.
    let(:binding_of) do
      lambda do |content = '1', **references|
        note = staff_note.call(content, **references)
        note.content_attributes['umi_selection_binding'].tap { note.delete }
      end
    end
    let(:held_reason) do
      lambda do |note|
        claim.call(note)
        nil
      rescue Umi::Shumabit::Selection::Held => e
        e.reason
      end
    end
    let(:public_reply) { -> { create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, message_type: :outgoing) } }
    let(:customer_message) do
      -> { create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming) }
    end

    it 'binds the one open options note, with its digests, from notes persisted before the approval' do
      binding = approval.content_attributes['umi_selection_binding']
      expect(binding).to eq('draft_note_id' => draft.id, 'note_sha256' => Digest::SHA256.hexdigest(draft.content),
                            'marker_sha256' => Digest::SHA256.hexdigest(Umi::Shumabit::SelectionOptions.canonical_json(marker)))
      expect(draft.id).to be < approval.id
      expect(claim.call(approval)).to include(kind: 'reply', draft_note_id: draft.id)
    end

    it 'leaves a bare number in a conversation without numbered drafts unbound' do
      expect(binding_of.call).to be_nil
      bridge_note.call(marker.except('options'))
      expect(binding_of.call).to be_nil
    end

    {
      'a plain reply note' => ->(spec) { spec.marker.except('options') },
      'a no_reply note' => ->(spec) { spec.marker.except('options', 'reply', 'staff').merge('outcome' => 'no_reply') },
      'a still_applies note' => lambda { |spec|
        spec.marker.except('options').merge('outcome' => 'still_applies', 'origin_note_id' => spec.draft.id,
                                            'origin_covered_message_ids' => [spec.incoming.id], 'origin_created_at' => spec.draft.created_at.to_i)
      }
    }.each do |name, newer_marker|
      it "never falls back to an older options note behind #{name}" do
        draft
        newer = bridge_note.call(newer_marker.call(self))
        expect(Umi::Shumabit::Selection.marker(newer.reload)).to be_present
        expect(binding_of.call).to eq('invalid' => 'no_target')
      end
    end

    it 'leaves nothing to bind once the only options note is deleted, and blocks an older one behind a deleted revision' do
      draft.update!(content: 'This message was deleted', content_attributes: { deleted: true })
      expect(binding_of.call).to be_nil

      older = bridge_note.call
      revision = bridge_note.call(marker.merge('revision_of' => older.id))
      expect(binding_of.call).to include('draft_note_id' => revision.id)
      revision.update!(content: 'This message was deleted', content_attributes: { deleted: true })
      expect(binding_of.call).to eq('invalid' => 'no_target')
    end

    it 'refuses to guess between two open drafts, but binds a revision over the draft it revises' do
      first = draft
      second = bridge_note.call
      expect(binding_of.call).to eq('invalid' => 'ambiguous_target')
      second.delete
      revision = bridge_note.call(marker.merge('revision_of' => first.id))
      expect(binding_of.call).to include('draft_note_id' => revision.id)
    end

    it 'holds a stale options note after a customer message or a public reply' do
      draft
      customer_message.call
      expect(binding_of.call).to eq('invalid' => 'stale_target')
      fresh = bridge_note.call
      expect(binding_of.call).to include('draft_note_id' => fresh.id)
      public_reply.call
      expect(binding_of.call).to eq('invalid' => 'stale_target')
    end

    it 'holds an options note already approved, or closed before any claim, as stale' do
      approval
      expect(binding_of.call).to eq('invalid' => 'stale_target')
      Umi::Shumabit::Selection.new(conversation, approval.id).close!
      expect(approval.reload.content_attributes['umi_selection']).to eq('closed' => true, 'steps' => {})
      note = staff_note.call('1')
      expect(note.content_attributes['umi_selection_binding']).to eq('invalid' => 'stale_target')
      expect(held_reason.call(note)).to eq('stale_target')
    end

    it 'requires every supplied reply reference to name the latest options note' do
      draft.update_column(:source_id, 'wamid.draft')
      other = create(:message, account: account, inbox: inbox, conversation: conversation, source_id: 'wamid.other', message_type: :outgoing,
                               private: true, sender: staff)
      expect(binding_of.call('1', in_reply_to: draft.id)).to include('draft_note_id' => draft.id)
      expect(binding_of.call('1', in_reply_to_external_id: 'wamid.draft')).to include('draft_note_id' => draft.id)
      expect(binding_of.call('1', in_reply_to: draft.id, in_reply_to_external_id: 'wamid.draft')).to include('draft_note_id' => draft.id)
      [{ in_reply_to: incoming.id }, { in_reply_to: 999_999_999 }, { in_reply_to: "#{draft.id}x" },
       { in_reply_to_external_id: 'wamid.missing' }, { in_reply_to: draft.id, in_reply_to_external_id: other.source_id }].each do |refs|
        expect(binding_of.call('1', **refs)).to eq('invalid' => 'no_target'), refs.inspect
      end
    end

    # A supplied reference that is malformed is unresolved, never absent: it must not fall back to the latest draft.
    it 'holds a blank external id or a false internal id, alone or beside a valid reference' do
      draft.update_column(:source_id, 'wamid.draft')
      [{ in_reply_to_external_id: '   ' }, { in_reply_to: false }, { in_reply_to: draft.id, in_reply_to_external_id: '   ' },
       { in_reply_to: false, in_reply_to_external_id: 'wamid.draft' }].each do |refs|
        expect(binding_of.call('1', **refs)).to eq('invalid' => 'no_target'), refs.inspect
      end
    end

    it 'refuses a reply reference to an older draft while a newer one exists, and an external id that matches twice' do
      draft.update_column(:source_id, 'wamid.draft')
      revision = bridge_note.call(marker.merge('revision_of' => draft.id))
      expect(binding_of.call('1', in_reply_to: draft.id)).to eq('invalid' => 'no_target')
      revision.update_column(:source_id, 'wamid.twice')
      create(:message, account: account, inbox: inbox, conversation: conversation, source_id: 'wamid.twice', private: true,
                       message_type: :outgoing, sender: staff)
      expect(binding_of.call('1', in_reply_to_external_id: 'wamid.twice')).to eq('invalid' => 'no_target')
      expect(binding_of.call('1', in_reply_to: revision.id)).to include('draft_note_id' => revision.id)
    end

    it 'holds a reply reference to a stale options note' do
      draft
      customer_message.call
      expect(binding_of.call('1', in_reply_to: draft.id)).to eq('invalid' => 'stale_target')
    end

    it 'never binds an approval written while the gate was off, by the bridge user or without a signed-in session' do
      draft
      off = with_modified_env(UMI_SHUMABIT_SELECTION_INBOX_IDS: '') { staff_note.call('1') }
      guard_off = with_modified_env(UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false') { staff_note.call('1') }
      canary = with_modified_env(UMI_SHUMABIT_SELECTION_CONVERSATION_IDS: (conversation.display_id + 1).to_s) { staff_note.call('1') }
      unsigned = create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true,
                                  message_type: :outgoing, content: '1')
      by_bridge = Umi::SignedInNoteProvenance.signed_in_sender(bridge.id) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                         content: '1')
      end
      [off, guard_off, canary, unsigned, by_bridge].each do |note|
        expect(note.content_attributes).not_to have_key('umi_selection_binding')
        expect(held_reason.call(note)).to be_present
      end
      expect(held_reason.call(off)).to eq('no_target')
    end

    it 'keeps the first binding when the target is deleted or a newer draft lands' do
      approval
      newer = bridge_note.call
      expect(approval.reload.content_attributes.dig('umi_selection_binding', 'draft_note_id')).to eq(draft.id)
      expect(held_reason.call(approval)).to eq('superseded')

      newer.destroy!
      draft.update!(content: 'This message was deleted', content_attributes: { deleted: true })
      expect(held_reason.call(approval)).to eq('target_changed')
    end
  end

  describe 'binding edge cases' do
    let(:bridge_note) do
      lambda do |note_marker = marker|
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                         content: draft_content, content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => note_marker })
      end
    end
    let(:held_reason) do
      lambda do |note|
        claim.call(note)
        nil
      rescue Umi::Shumabit::Selection::Held => e
        e.reason
      end
    end

    it 'checks at the claim that the bound target is older than the approval' do
      approval
      later = bridge_note.call
      binding = approval.content_attributes['umi_selection_binding'].merge(
        'draft_note_id' => later.id, 'note_sha256' => Digest::SHA256.hexdigest(later.content)
      )
      approval.update_columns(content_attributes: approval.content_attributes.merge('umi_selection_binding' => binding))
      expect(held_reason.call(approval)).to eq('no_target')
    end

    it 'blocks fallback behind a deleted bridge note' do
      draft
      deleted = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true,
                                 message_type: :outgoing, content: 'note')
      deleted.update!(content: 'This message was deleted', content_attributes: { deleted: true })
      expect(staff_note.call('1').content_attributes['umi_selection_binding']).to eq('invalid' => 'no_target')
    end

    it 'does not count an older draft closed before any claim as a second open draft' do
      first = approval
      Umi::Shumabit::Selection.new(conversation, first.id).close!
      fresh = bridge_note.call
      expect(staff_note.call('1').content_attributes['umi_selection_binding']).to include('draft_note_id' => fresh.id)
    end

    it 'calls an already-approved latest draft stale even with an unrelated open older draft' do
      bridge_note.call
      latest = bridge_note.call
      staff_note.call('1', in_reply_to: latest.id)
      expect(staff_note.call('1').content_attributes['umi_selection_binding']).to eq('invalid' => 'stale_target')
    end

    it 'never replaces an existing owner of the target' do
      approval
      draft.update_columns(content_attributes: draft.content_attributes.merge('umi_selection_source_id' => approval.id + 1000))
      expect(held_reason.call(approval)).to eq('already_used')
      expect(draft.reload.content_attributes['umi_selection_source_id']).to eq(approval.id + 1000)
    end
  end
end
# rubocop:enable Rails/SkipsModelValidations
