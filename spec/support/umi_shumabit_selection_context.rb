# frozen_string_literal: true

# A WhatsApp Cloud conversation with one customer message, a trusted bridge draft that carries numbered options, and
# every numbered-action setting on. `approval` is a signed-in staff note typed after the draft, so its target binding is
# stamped when it is created.
RSpec.shared_context 'with a numbered Shumabit draft' do # rubocop:disable RSpec/MultipleMemoizedHelpers
  let(:account) { create(:account) }
  let(:bridge) { create(:user, account: account, role: :administrator) }
  let(:staff) { create(:user, account: account, role: :agent) }
  let(:channel) do
    create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false)
  end
  let(:inbox) { channel.inbox }
  let(:contact) { create(:contact, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let!(:incoming) do
    create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact, message_type: :incoming,
                     content: 'Do you have the linen top in M?')
  end
  let(:reply) { 'Yes, the linen top is available in M.' }
  let(:commands) { { 'send-product' => '/send-product 123', 'draft-order-create' => '/draft-order 123:2 market=TH' } }
  let(:items) do
    [{ 'kind' => 'reply', 'sha256' => Digest::SHA256.hexdigest(reply) }] +
      commands.map { |kind, command| { 'kind' => kind, 'command' => command, 'sha256' => Digest::SHA256.hexdigest(command) } }
  end
  let(:options) do
    { 'version' => 1, 'contact_id' => contact.id, 'tail_message_id' => incoming.id, 'dropped' => 0, 'items' => items }
  end
  let(:marker) do
    { 'contract' => 'assist-v1', 'policy_version' => 'draft-v1', 'row_key' => "#{account.id}:#{incoming.id}",
      'covered_message_ids' => [incoming.id], 'source_message_id' => incoming.id, 'eligible_after' => 0,
      'seen_digest' => Umi::ShumabitReply::Evidence.seen_digest([incoming.id]), 'outcome' => 'reply', 'reply' => reply,
      'staff' => nil, 'options' => options }
  end
  let(:head) { "Shumabit draft\nCustomer, in English:\nDo you have the linen top in M?" }
  let(:draft_content) { "#{head}\n\nReply to send:\n#{reply}\n\n#{Umi::Shumabit::SelectionOptions.render_options(options)}" }
  let(:draft) do
    create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, private: true, message_type: :outgoing,
                     content: draft_content, content_attributes: { 'shumabit_bridge' => true, 'shumabit_draft' => marker })
  end
  let(:approval_text) { '1+2' }
  let(:approval) do
    draft
    Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                       content: approval_text)
    end
  end
  let(:base_path) { "/api/v1/accounts/#{account.id}/umi/shumabit/conversations/#{conversation.display_id}" }
  let(:steps_path) { "#{base_path}/selection_steps" }
  let(:replies_path) { "#{base_path}/replies" }
  let(:bridge_headers) { bridge.create_new_auth_token }

  before do
    allow(SendReplyJob).to receive(:perform_later)
    ENV['UMI_COMMERCE_BRIDGE_USER_ID'] = bridge.id.to_s
    ENV['UMI_COMMERCE_ACCOUNT_ID'] = account.id.to_s
    ENV['UMI_COMMERCE_CLOUD_INBOX_ID'] = inbox.id.to_s
    ENV['UMI_BRIDGE_PUBLIC_SEND_GUARD'] = 'true'
    ENV['UMI_SHUMABIT_SELECTION_INBOX_IDS'] = inbox.id.to_s
    ENV['UMI_SHUMABIT_REPLY_INBOX_IDS'] = inbox.id.to_s
  end

  around do |example|
    with_modified_env UMI_COMMERCE_BRIDGE_USER_ID: nil, UMI_COMMERCE_ACCOUNT_ID: nil, UMI_COMMERCE_META_INBOX_ID: nil,
                      UMI_COMMERCE_CLOUD_INBOX_ID: nil, UMI_COMMERCE_CLOUD_INBOX_IDS: nil, UMI_BRIDGE_PUBLIC_SEND_GUARD: nil,
                      UMI_SHUMABIT_SELECTION_INBOX_IDS: nil, UMI_SHUMABIT_REPLY_INBOX_IDS: nil,
                      UMI_SHUMABIT_SELECTION_CONVERSATION_IDS: nil, UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: nil do
      example.run
    end
  end
end
