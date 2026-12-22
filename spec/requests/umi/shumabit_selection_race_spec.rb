# frozen_string_literal: true

require 'rails_helper'

# Claims and numbered writes take the account, the contact, the conversation, the approval and the target, in that
# order, which is also the contact-then-conversation order of the other contact writers. Concurrent calls serialize and
# never deadlock, and each step runs at most once.
RSpec.describe 'Numbered approval steps under concurrency', type: :request do
  self.use_transactional_tests = false

  include_context 'with a numbered Shumabit draft'

  let(:approval_text) { '1+3' }
  let(:claim_params) { { source_message_id: approval.id, action: 'claim', option: 1 } }
  let(:in_thread) do
    lambda do |role = nil, &block|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Thread.current[:umi_selection_role] = role
          block.call
        end
      end
    end
  end
  let(:request) do
    lambda do |verb, path, params|
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.public_send(verb, path, params: params, headers: bridge_headers, as: :json)
      [session.response.status, session.response.parsed_body]
    end
  end

  around do |example|
    example.run
  ensure
    stub_request(:any, /graph.facebook.com/)
    user_ids = AccountUser.where(account_id: account.id).pluck(:user_id)
    conversation_ids = account.conversations.pluck(:id)
    Umi::ShopifyDraftLink.where(account_id: account.id).delete_all
    perform_enqueued_jobs(only: ActiveRecord::DestroyAssociationAsyncJob) do
      account.conversations.destroy_all
      account.contacts.destroy_all
      account.destroy!
      User.where(id: user_ids).destroy_all
    end
    Audited::Audit.where(associated_type: 'Account', associated_id: account.id)
                  .or(Audited::Audit.where(auditable_type: 'Conversation', auditable_id: conversation_ids)).delete_all
  end

  it 'lets exactly one of two concurrent claims of an option win' do
    approval
    bridge_headers
    results = Array.new(2) { in_thread.call { request.call(:post, steps_path, claim_params) } }.map(&:value)
    expect(results.map(&:first).sort).to eq([200, 422])
    expect(results.filter_map { |_, body| body['reason'] }).to eq(['already_claimed'])
  end

  it 'creates one message for two concurrent replies of the same step' do
    approval
    bridge_headers
    request.call(:post, steps_path, claim_params)
    body = { source_message_id: approval.id, selection: { source_message_id: approval.id, option: 1 }, content: reply,
             sha256: Digest::SHA256.hexdigest(reply) }
    results = Array.new(2) { in_thread.call { request.call(:post, replies_path, body) } }.map(&:value)
    expect(results.map(&:first)).to eq([200, 200])
    expect(results.map { |_, response| response['status'] }.sort).to eq(%w[created done])
    expect(conversation.messages.where(private: false, message_type: :outgoing).count).to eq(1)
  end

  context 'with a numbered contact save' do
    let(:approval_text) { '2' }
    let(:commands) { { 'contact-save' => "/contact-save\nemail: Buyer@Example.Invalid" } }
    let(:claim_params) { { source_message_id: approval.id, action: 'claim', option: 2 } }

    it 'writes an approved contact save only once across concurrent dispatches' do
      approval
      bridge_headers
      request.call(:post, steps_path, claim_params)
      allow(Umi::Shumabit::ContactSave).to receive(:perform!).and_call_original
      path = "#{base_path}/contact_saves"
      body = { source_message_id: approval.id, selection: { source_message_id: approval.id, option: 2 } }

      results = Array.new(2) { in_thread.call { request.call(:post, path, body) } }.map(&:value)

      expect(results).to eq([[200, { 'status' => 'done', 'result' => { 'contact_id' => contact.id } }]] * 2)
      expect(Umi::Shumabit::ContactSave).to have_received(:perform!).once
      expect(contact.reload.email).to eq('buyer@example.invalid')
    end
  end

  # Serial ids give the order, not commit order: the earlier id commits last, and each binding was computed without
  # seeing the other, so both are valid.
  it 'lets only the earliest valid binding by id own the draft when two approvals commit in reverse order' do
    draft
    inserted = Queue.new
    release = Queue.new
    note = lambda do
      Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
        create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                         content: '1')
      end
    end
    begin
      first = in_thread.call do
        ActiveRecord::Base.transaction do
          inserted << note.call.id
          release.pop(timeout: 30)
        end
      end
      earlier_id = Timeout.timeout(10) { inserted.pop }
      second = in_thread.call { note.call }
      later = Timeout.timeout(10) { second.value }
    ensure
      # A failure or timeout above must never leave the first transaction waiting.
      release << true
      [first, second].compact.each { |thread| thread.join(10) }
    end
    earlier = Message.find(earlier_id)
    expect(earlier.id).to be < later.id
    [earlier, later].each { |item| expect(item.content_attributes['umi_selection_binding']).to include('draft_note_id' => draft.id) }

    expect { Umi::Shumabit::Selection.new(conversation, later.id).claim!(1) }
      .to raise_error(Umi::Shumabit::Selection::Held) { |error| expect(error.reason).to eq('already_used') }
    expect(draft.reload.content_attributes).not_to have_key('umi_selection_source_id')
    expect(Umi::Shumabit::Selection.new(conversation, earlier.id).claim!(1)).to include(draft_note_id: draft.id)
    expect(draft.reload.content_attributes['umi_selection_source_id']).to eq(earlier.id)
  end

  it 'serializes with the commerce projection and a typed draft link on the same contact without deadlock' do
    approval
    bridge_headers
    create(:integrations_hook, :shopify, account: account, reference_id: 'umi.myshopify.com')
    typed = Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                       content: '/draft-order 123:2 market=TH')
    end
    source = "umi-cw-a#{account.id}-c#{conversation.display_id}-m#{typed.id}"
    client = instance_double(ShopifyAPI::Clients::Graphql::Admin)
    allow(Umi::Shopify::ClientFactory).to receive(:graphql_client_for).and_return(client)
    allow(Umi::Shopify::DraftLinkReconcileJob).to receive(:perform_later)
    shopify_draft = {
      'id' => 'gid://shopify/DraftOrder/99', 'name' => '#D99', 'updatedAt' => Time.current.iso8601, 'status' => 'OPEN', 'order' => nil,
      'customer' => nil, 'tags' => [source],
      'customAttributes' => [{ 'key' => 'umi_chatwoot_source', 'value' => source }, { 'key' => 'umi_market', 'value' => 'TH' }],
      'totalPriceSet' => { 'presentmentMoney' => { 'amount' => '2000.00', 'currencyCode' => 'THB' } },
      'lineItems' => { 'nodes' => [{ 'quantity' => 2, 'variant' => { 'id' => 'gid://shopify/ProductVariant/123' } }],
                       'pageInfo' => { 'hasNextPage' => false } }
    }
    allow(client).to receive(:query).and_return(instance_double(ShopifyAPI::Clients::HttpResponse,
                                                                body: { 'data' => { 'draftOrder' => shopify_draft } }))
    holding = Queue.new
    release = Queue.new
    # The claim stops while it holds the account and contact locks, before it locks the conversation.
    allow(Conversation).to receive(:lock).and_wrap_original do |original, *args|
      if Thread.current[:umi_selection_role] == :holder
        holding << true
        release.pop
      end
      original.call(*args)
    end

    claim = in_thread.call(:holder) { request.call(:post, steps_path, claim_params) }
    Timeout.timeout(10) { holding.pop }
    projection = in_thread.call { Umi::Funnel::CommerceProjection.refresh(Conversation.find(conversation.id)) }
    draft_link = in_thread.call do
      request.call(:post, "/api/v1/accounts/#{account.id}/umi/shopify/conversations/#{conversation.display_id}/draft_commands",
                   { source_message_id: typed.id, contact_id: contact.id, draft_order_id: 'gid://shopify/DraftOrder/99' })
    end
    sleep 0.5
    expect([projection, draft_link].map(&:alive?)).to eq([true, true])
    release << true

    Timeout.timeout(20) do
      expect(claim.value.first).to eq(200)
      projection.value
      expect(draft_link.value).to match([200, hash_including('status' => 'linked')])
    end
    expect(approval.reload.content_attributes.dig('umi_selection', 'steps', '1', 'state')).to eq('claimed')
  end
end
