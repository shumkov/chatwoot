# frozen_string_literal: true

require 'rails_helper'

# Columns are written directly to simulate state the native paths cannot produce, such as a tampered record.
# rubocop:disable Rails/SkipsModelValidations

# A numbered reply is a human reply by the approving operator, so in a Captain inbox it opens a pending conversation
# exactly as a hand-sent reply would.
RSpec.describe 'Numbered reply in a Captain conversation', type: :request do
  include_context 'with a numbered Shumabit draft'

  let(:approval_text) { '1' }

  before do
    create(:captain_inbox, inbox: inbox, captain_assistant: create(:captain_assistant, account: account))
    allow(Conversations::ActivityMessageJob).to receive(:perform_later)
  end

  it 'opens the pending conversation and records the Captain hand-over activity' do
    approval
    conversation.update_columns(status: Conversation.statuses[:pending])
    post steps_path, params: { source_message_id: approval.id, action: 'claim', option: 1 }, headers: bridge_headers, as: :json
    expect(response).to have_http_status(:ok), response.body

    post replies_path, params: { source_message_id: approval.id, selection: { source_message_id: approval.id, option: 1 }, content: reply,
                                 sha256: Digest::SHA256.hexdigest(reply) }, headers: bridge_headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(conversation.reload.status).to eq('open')
    expect(Conversations::ActivityMessageJob).to have_received(:perform_later)
  end
end
# rubocop:enable Rails/SkipsModelValidations
