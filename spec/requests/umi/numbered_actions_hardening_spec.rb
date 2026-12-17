# frozen_string_literal: true

require 'rails_helper'

# Columns are written directly to simulate edits that skip callbacks.
# rubocop:disable Rails/SkipsModelValidations

# Ways around the numbered-action checks that the main specs do not reach: text that only becomes an approval when
# rendered, an approval edited before its first step, a busy conversation, an outcome that may not carry options,
# request keys outside the JSON body, and a readback without the Shopify hook.
RSpec.describe 'Numbered actions hardening', type: :request do
  include_context 'with a numbered Shumabit draft'

  let(:claim) do
    lambda do |note = approval, option = 1|
      post steps_path, params: { source_message_id: note.id, action: 'claim', option: option }, headers: bridge_headers, as: :json
    end
  end
  let(:staff_note) do
    lambda do |content|
      draft
      Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                         content: content)
      end
    end
  end

  it 'binds only text typed as an approval, never text that Liquid renders into one' do
    note = staff_note.call('{{ "1" }}')
    expect(note.reload.content).to eq('1')
    expect(note.content_attributes).not_to have_key('umi_selection_binding')
    claim.call(note)
    expect(response.parsed_body['reason']).to eq('no_target')
  end

  it 'invalidates the binding of an approval edited before its first step' do
    approval.update!(content: '2')
    expect(approval.reload.content_attributes['umi_selection_binding']).to eq('invalid' => 'no_target')
    claim.call(approval, 2)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body['reason']).to eq('no_target')
  end

  it 'claims, writes and closes in a busy conversation without the message flood validation' do
    approval
    with_modified_env CONVERSATION_MESSAGE_PER_MINUTE_LIMIT: '1' do
      claim.call
      expect(response).to have_http_status(:ok), response.body
      post steps_path, params: { source_message_id: approval.id, action: 'close' }, headers: bridge_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include('closed' => true)
    end
  end

  # Only literal spaces may surround a bare-selection line; the bridge publishes the others.
  it 'reserves only space-padded bare-selection lines, as the bridge does' do
    expect(Umi::Shumabit::SelectionOptions.reserved_label?("Note\n\t1+2")).to be(false)
    expect(Umi::Shumabit::SelectionOptions.reserved_label?("Note\n 1+2 ")).to be(true)
    expect(Umi::Shumabit::SelectionOptions.reserved_label?("Note\nok 4 later")).to be(false)
  end

  it 'refuses options on any outcome other than reply and needs_staff' do
    command_items = items.drop(1)
    %w[no_reply non_actionable still_applies invalid].each do |outcome|
      expect(Umi::Shumabit::SelectionOptions.valid?(options.merge('items' => command_items), marker.merge('outcome' => outcome))).to be(false)
    end
    expect(Umi::Shumabit::SelectionOptions.valid?(options.merge('items' => command_items), marker.merge('outcome' => 'needs_staff'))).to be(true)
  end

  describe 'numbered request keys' do
    let(:approval_text) { '2' }
    let(:shares_path) { "/api/v1/accounts/#{account.id}/umi/shopify/conversations/#{conversation.display_id}/product_shares" }
    let(:body) do
      { source_message_id: approval.id, selection: { source_message_id: approval.id, option: 2 },
        facts: { product_id: 'gid://shopify/Product/10', title: 'Top', image_url: nil, canonical_url: 'https://umi.store/products/top?variant=123',
                 variant_id: '123', variant_title: 'Black / S' } }
    end

    before { claim.call(approval, 2) }

    it 'holds a key carried in the query string or a caller-supplied wrapper, before anything is read or created' do
      expect(Umi::Shopify::ClientFactory).not_to receive(:graphql_client_for)
      ["#{shares_path}?note=x", "#{shares_path}?facts[price]=1"].each do |path|
        expect { post path, params: body, headers: bridge_headers, as: :json }.not_to change(Message, :count)
        expect(response.parsed_body).to include('status' => 'held', 'reason' => 'payload_invalid'), path
      end
      [body.merge(product_share: { facts: { price: '1' } }), body.merge(product_share: 'x'), body.merge(product_share: body)].each do |wrapped|
        expect { post shares_path, params: wrapped, headers: bridge_headers, as: :json }.not_to change(Message, :count)
        expect(response).to have_http_status(:unprocessable_entity), wrapped[:product_share].inspect
        expect(response.parsed_body).to include('status' => 'held', 'reason' => 'payload_invalid')
      end
    end
  end

  describe 'draft readback without the Shopify hook' do
    let(:approval_text) { '3' }
    let(:draft_path) { "/api/v1/accounts/#{account.id}/umi/shopify/conversations/#{conversation.display_id}/draft_commands" }

    it 'answers a done step while the hook is gone and the gates are off' do
      approval
      claim.call(approval, 3)
      record = approval.reload.content_attributes['umi_selection']
      record['steps']['3'] = { 'state' => 'done', 'result' => { 'draft_order_id' => 'gid://shopify/DraftOrder/99' } }
      approval.update_columns(content_attributes: approval.content_attributes.merge('umi_selection' => record))
      with_modified_env UMI_SHUMABIT_SELECTION_INBOX_IDS: '', UMI_BRIDGE_PUBLIC_SEND_GUARD: 'false' do
        get draft_path, params: { source_message_id: approval.id, selection: { source_message_id: approval.id, option: 3 } }, headers: bridge_headers
      end
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to eq('status' => 'done', 'result' => { 'draft_order_id' => 'gid://shopify/DraftOrder/99' })
    end
  end
end
# rubocop:enable Rails/SkipsModelValidations
