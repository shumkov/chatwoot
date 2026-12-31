# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Umi::Funnel::OperatorQueue' do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account, working_hours_enabled: false) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, created_at: 10.days.ago) }
  let(:agent) { create(:user, account: account) }
  let(:start) { Time.iso8601('2026-10-01T13:55:00Z') }
  let(:as_of) { Time.iso8601('2026-10-02T02:05:00Z') }
  let(:queue) { Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start, as_of: as_of) }

  around do |example|
    stub_request(:post, /graph.facebook.com/)
    with_modified_env UMI_FUNNEL_ACCOUNT_IDS: account.id.to_s, UMI_FUNNEL_STARTED_AT: '2026-09-01T00:00:00Z',
                      UMI_FUNNEL_CLASSIFIER_MODE: 'off', UMI_FUNNEL_CLASSIFIER_INBOX_IDS: inbox.id.to_s do
      if example.metadata[:committed]
        begin
          example.run
        ensure
          perform_enqueued_jobs(only: ActiveRecord::DestroyAssociationAsyncJob) do
            account.conversations.destroy_all
            account.contacts.destroy_all
            account.destroy!
          end
        end
      else
        ApplicationRecord.transaction(isolation: :repeatable_read) do
          example.run
          raise ActiveRecord::Rollback
        end
      end
    end
  end

  describe 'message window capability' do
    let(:inbox) { create(:inbox, account: account, channel: create(:channel_facebook_page, account: account)) }

    before do
      allow(GlobalConfigService).to receive(:load).with('ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT', nil).and_return(nil)
    end

    it 'exposes the expired native capability on list and detail even after a generic human answer clears waiting' do
      conversation.update!(display_id: 1181)
      incoming = create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, created_at: as_of - 25.hours)
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :outgoing, sender: agent,
                       created_at: as_of - 24.hours)
      detail = queue.show(1181)
      list = queue.index
      expect(detail).to include(schema_version: 1, capabilities: { message_window_version: 1, ad_origin_window_version: 1 })
      expect(list[:capabilities]).to eq(detail[:capabilities])
      expect(detail[:conversation][:waiting]).to be_nil
      expect(list[:conversations].sole[:message_window]).to eq(detail[:conversation][:message_window])
      expect(detail[:conversation][:message_window]).to include(can_reply: false, state: 'closed',
                                                                standard_expires_at: (incoming.created_at + 24.hours).utc.iso8601(6))
    end

    it 'extends the deadline on new incoming while retaining the unanswered burst identity' do
      first = create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, created_at: start)
      latest = create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, created_at: as_of - 1.minute)
      row = queue.show(conversation.reload.display_id)[:conversation]
      expect(row[:waiting][:message_id]).to eq(first.id)
      expect(row[:message_window]).to include(last_incoming_message_id: latest.id,
                                              standard_expires_at: (latest.created_at + 24.hours).utc.iso8601(6))
    end

    it 'closes with clock passage without changing the semantic revision' do
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, created_at: start)
      early = queue.show(conversation.reload.display_id)[:conversation]
      later = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start, as_of: start + 24.hours)
                                        .show(conversation.display_id)[:conversation]
      expect(early[:message_window][:state]).to eq('standard_open')
      expect(later[:message_window][:state]).to eq('closed')
      expect(later[:revision]).to eq(early[:revision])
      expect(later[:message_window][:policy_revision]).to eq(early[:message_window][:policy_revision])
    end

    it 'bounds live window history queries across a page of conversations' do
      5.times do
        thread = create(:conversation, account: account, inbox: inbox)
        create(:message, account: account, inbox: inbox, conversation: thread, created_at: as_of - 1.minute)
      end
      queries = []
      subscriber = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/SELECT .*FROM "messages"/m) }
      result = travel_to(as_of) do
        live_queue = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start)
        ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') { live_queue.index }
      end
      expect(result[:conversations].size).to eq(5)
      expect(result[:conversations].map { |row| row[:message_window][:state] }).to all(eq('standard_open'))
      expect(queries.size).to eq(2)
    end

    describe 'verified Meta ad-origin window' do
      let(:origin_at) { as_of - 3.days }
      let(:ad_attributes) do
        { referral: { 'source' => 'ADS', 'type' => 'OPEN_THREAD', 'ad_id' => '120252251820030415' }, meta_source_timestamp: origin_at.iso8601(3) }
      end
      let(:instagram) do
        create(:conversation, account: account, inbox: inbox, additional_attributes: { type: 'instagram_direct_message' })
      end

      around do |example|
        with_modified_env(UMI_META_AD_ORIGIN_7D_VERIFIED_CHANNELS: 'messenger') { example.run }
      end

      def ad_incoming(thread, at: origin_at + 2.seconds)
        create(:message, account: account, inbox: inbox, conversation: thread, message_type: :incoming, created_at: at,
                         source_id: "mid-#{SecureRandom.hex(4)}", content_attributes: ad_attributes)
      end

      it 'keys window policy by messaging channel so verified Messenger does not open Page-linked Instagram on the same inbox' do
        origin = ad_incoming(conversation)
        ad_incoming(instagram)

        rows = queue.index[:conversations].index_by { |row| row[:id] }
        expect(rows[conversation.id][:message_window]).to include(messaging_channel: 'messenger', ad_origin_extension: 'verified',
                                                                  ad_origin_message_id: origin.id, state: 'standard_open', can_reply: true,
                                                                  standard_window_source: 'ad_origin_7d',
                                                                  standard_expires_at: (origin_at + 7.days).utc.iso8601(6))
        expect(rows[instagram.id][:message_window]).to include(messaging_channel: 'instagram', ad_origin_extension: 'unverified',
                                                               state: 'closed', can_reply: false, ad_origin_expires_at: nil)
        expect(queue.show(conversation.reload.display_id)[:conversation][:message_window]).to eq(rows[conversation.id][:message_window])
      end

      it 'agrees with the native reply gate for both channels' do
        ad_incoming(conversation)
        ad_incoming(instagram)
        rows = travel_to(as_of) { Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start).index[:conversations] }

        expect(rows.pluck(:id)).to contain_exactly(conversation.id, instagram.id)
        travel_to(as_of) do
          rows.each { |row| expect(row[:message_window][:can_reply]).to eq(Conversation.find(row[:id]).can_reply?) }
        end
      end

      it 'fails closed when an earlier resolved conversation exists on the same contact thread' do
        earlier = create(:conversation, account: account, inbox: inbox, contact: conversation.contact,
                                        contact_inbox: conversation.contact_inbox, status: :resolved, updated_at: start - 1.day)
        create(:message, account: account, inbox: inbox, conversation: earlier, message_type: :incoming, created_at: origin_at - 1.day)
        ad_incoming(conversation)

        expect(queue.show(conversation.reload.display_id)[:conversation][:message_window])
          .to include(ad_origin_extension: 'unverified', state: 'closed', can_reply: false)
      end

      it 'batch-loads contact thread evidence for a page of ad conversations in one query' do
        threads = Array.new(4) { create(:conversation, account: account, inbox: inbox) }
        threads.each { |thread| ad_incoming(thread) }
        queries = []
        subscriber = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/SELECT .*FROM "messages"/m) }
        result = travel_to(as_of) do
          live_queue = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start)
          ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') { live_queue.index }
        end

        expect(result[:conversations].map { |row| row[:message_window][:ad_origin_extension] }).to all(eq('verified'))
        expect(queries.size).to eq(3)
      end
    end
  end

  describe 'Meta external echoes', :aggregate_failures, :committed do
    let(:inbox) { create(:inbox, account: account, channel: create(:channel_facebook_page, account: account)) }

    before do
      stub_request(:delete, /graph.facebook.com/)
    end

    def incoming_at(time)
      conversation.update!(waiting_since: nil) if conversation.messages.empty?
      create(:message, account: account, conversation: conversation, sender: conversation.contact, created_at: time)
    end

    def staff_reply_at(time)
      create(:message, account: account, conversation: conversation, message_type: :outgoing, sender: agent, created_at: time)
    end

    def echo_at(time, **attributes)
      Message.create!(account: account, inbox: inbox, conversation: conversation, message_type: :outgoing, created_at: time,
                      content: 'Reply from Meta', content_attributes: { external_echo: true, **attributes })
    end

    def expect_waiting_for(incoming)
      expect(conversation.reload.waiting_since).to eq(incoming.created_at)
      expect(queue.index[:conversations].sole[:waiting]).to include(message_id: incoming.id)
    end

    def expect_answered
      expect(conversation.reload.waiting_since).to be_nil
      expect(queue.index[:conversations].sole[:waiting]).to be_nil
    end

    it 'keeps a first inbound waiting after one quick echo' do
      incoming = incoming_at(start)
      echo = echo_at(start + 15.seconds)

      expect_waiting_for(incoming)
      expect(conversation.first_reply_created_at).to be_nil
      expect(queue.show(conversation.display_id)[:conversation][:messages].last).to include(id: echo.id, human: false)
    end

    it 'keeps the second and third quick echoes from clearing the inbound' do
      incoming = incoming_at(start)
      [2, 5, 12].each { |seconds| echo_at(start + seconds.seconds) }

      expect_waiting_for(incoming)
      expect(queue.show(conversation.display_id)[:conversation][:messages].drop(1)).to all(include(human: false))
    end

    it 'keeps the earlier inbound waiting after a customer unsends the inbound that triggered the echo' do
      first = incoming_at(start)
      unsent = incoming_at(start + 1.minute)
      echo = echo_at(start + 62.seconds)
      expect_waiting_for(first)

      unsent.update!(deleted: true)

      expect_waiting_for(first)
      detail = queue.show(conversation.display_id)[:conversation]
      expect(detail[:waiting]).to include(message_ids: [first.id])
      expect(detail[:messages].last).to include(id: echo.id, human: false)
    end

    it 'ignores a deleted staff reply between an inbound and an echo' do
      incoming = incoming_at(start)
      staff_reply_at(start + 2.seconds).update!(deleted: true)
      echo = echo_at(start + 5.seconds)

      detail = queue.show(conversation.reload.display_id)[:conversation]
      expect(detail[:waiting]).to include(message_id: incoming.id)
      expect(detail[:messages].last).to include(id: echo.id, human: false)
    end

    it 'keeps a returning customer waiting after a quick echo despite an earlier staff reply' do
      incoming_at(start - 1.day)
      staff_reply_at(start - 1.day + 1.minute)
      incoming = incoming_at(start)
      echo_at(start + 3.seconds)

      expect_waiting_for(incoming)
    end

    it 'lets a later manual echo answer the inbound' do
      incoming_at(start)
      echo_at(start + 45.seconds)

      expect_answered
    end

    it 'lets an attributed staff reply answer the inbound and leaves a subsequent quick echo human' do
      incoming_at(start)
      staff_reply_at(start + 4.seconds)
      echo = echo_at(start + 5.seconds)

      expect_answered
      expect(queue.show(conversation.display_id)[:conversation][:messages].last).to include(id: echo.id, human: true)
    end

    it 'honors a persisted auto_reply flag outside the timing window' do
      incoming = incoming_at(start)
      echo = echo_at(start + 45.seconds, auto_reply: true)

      expect(echo.reload.content_attributes['auto_reply']).to be(true)
      expect_waiting_for(incoming)
    end

    it 'classifies unflagged historical echoes on a page using the batched messages' do
      4.times do
        thread = create(:conversation, account: account, inbox: inbox)
        inbound = create(:message, account: account, conversation: thread, created_at: start)
        attributes = inbound.attributes.except('id').merge('message_type' => 'outgoing', 'sender_id' => nil, 'sender_type' => nil,
                                                           'content_attributes' => { external_echo: true }, 'created_at' => start + 2.seconds)
        Message.insert_all!([attributes]) # rubocop:disable Rails/SkipsModelValidations
      end

      queries = []
      subscriber = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/SELECT .*FROM "messages"/m) }
      result = ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') { queue.index }
      expect(result[:conversations].size).to eq(4)
      expect(result[:conversations].pluck(:waiting)).to all(include(:message_id))
      expect(queries.size).to eq(1)
    end
  end

  it 'keeps a customer waiting after an automatic acknowledgement template' do
    incoming = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    create(:message, conversation: conversation, message_type: :template, created_at: start + 5.minutes,
                     content: 'Sorry to keep you waiting.', content_attributes: { umi_customer_acknowledgement: { mode: 'day' } })
    expect(queue.show(conversation.reload.display_id)[:conversation][:waiting][:message_id]).to eq(incoming.id)
  end

  it 'exposes every incoming ID so a purchase after a collaboration in the same burst can notify Mai' do
    first = create(:message, conversation: conversation, message_type: :incoming, created_at: start, content: 'Can we collaborate?')
    second = create(:message, conversation: conversation, message_type: :incoming, created_at: start + 1.minute,
                              content: 'Also, can I buy this dress?')
    expect(queue.show(conversation.reload.display_id)[:conversation][:waiting][:message_ids]).to eq([first.id, second.id])
  end

  it 'invalidates judgments on human label changes but not its own collaboration projection' do
    conversation.update_labels(['intent-product-details'])
    first = queue.show(conversation.reload.display_id)[:conversation]
    expect(first[:labels]).to eq(['intent-product-details'])
    conversation.add_labels(['collaboration-pending'])
    expect(queue.show(conversation.display_id)[:conversation][:revision]).to eq(first[:revision])
    conversation.add_labels(['support-refund'])
    expect(queue.show(conversation.display_id)[:conversation][:revision]).not_to eq(first[:revision])
  end

  describe 'collaboration label projection' do
    let!(:activity) do
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: conversation.contact,
                       message_type: :incoming, created_at: start)
    end

    it 'rejects a message committed before the projection lock while its conversation callback is still pending', :committed do
      baseline = queue.show(conversation.reload.display_id)[:conversation]
      inserted = false
      allow(Account).to receive(:find).and_wrap_original do |original, *args|
        result = original.call(*args)
        unless inserted
          inserted = true
          attributes = activity.attributes.except('id').merge('content' => 'I also want to buy a dress', 'created_at' => start + 1.minute)
          Thread.new do
            # Reproduce the committed row before Message's after_commit callback updates its conversation.
            ApplicationRecord.connection_pool.with_connection { Message.insert_all!([attributes]) } # rubocop:disable Rails/SkipsModelValidations
          end.value
        end
        result
      end
      expect do
        queue.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: true)
      end.to(raise_error { |error| expect(error.class.name).to eq('Umi::Funnel::OperatorQueue::StaleRevision') })
      expect(conversation.reload.label_list).to be_empty
    end

    it 'does not lock a conversation while waiting behind account-scoped privacy work', :committed do
      baseline = queue.show(conversation.reload.display_id)[:conversation]
      worker = nil
      backend = Queue.new
      begin
        account.with_lock('FOR NO KEY UPDATE') do
          worker = Thread.new do
            ApplicationRecord.connection_pool.with_connection do |connection|
              backend << connection.select_value('SELECT pg_backend_pid()')
              queue.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: true)
            end
          end
          pid = backend.pop
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          until ApplicationRecord.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid.to_i}") == 'Lock'
            raise 'Projection did not reach the account lock' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep 0.01
          end
          expect(conversation.with_lock('FOR UPDATE NOWAIT') { conversation.id }).to eq(conversation.id)
        end
      ensure
        worker&.value
      end
    end

    it 'preserves a human label committed before projection acquires the conversation lock', :committed do
      baseline = queue.show(conversation.reload.display_id)[:conversation]
      changed = false
      allow(Account).to receive(:find).and_wrap_original do |original, *args|
        result = original.call(*args)
        unless changed
          changed = true
          Thread.new do
            ApplicationRecord.connection_pool.with_connection { Conversation.find(conversation.id).add_labels(['support-refund']) }
          end.value
        end
        result
      end
      expect do
        queue.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: true)
      end.to(raise_error { |error| expect(error.class.name).to eq('Umi::Funnel::OperatorQueue::StaleRevision') })
      expect(conversation.reload.label_list).to eq(['support-refund'])
      expect(conversation.status).to eq('open')
    end

    it 'clears a managed label when the last qualifying activity is deleted' do
      conversation.add_labels(%w[collaboration-pending intent-product-details])
      activity.update!(content_attributes: { deleted: true })
      expect(queue.show(conversation.reload.display_id)[:conversation][:active_since]).to be_nil
      state = queue.collaboration_projection(conversation.display_id)[:projection]
      expect(state).to include(excluded: true, exclusion_reason: 'inactive')
      queue.project_collaboration(conversation.display_id, expected_revision: state[:projection_revision], member: false)
      expect(conversation.reload.label_list).to eq(['intent-product-details'])
      expect(conversation.status).to eq('open')
    end

    it 'changes only its label without closing an unanswered collaboration and preserves analysis revision' do
      create(:message, conversation: conversation, message_type: :incoming, created_at: start)
      conversation.update_labels(['intent-product-details'])
      baseline = queue.show(conversation.reload.display_id)[:conversation]
      result = queue.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: true)
      expect(result[:projection]).to include(member: true, status: 'open', excluded: false)
      expect(result[:revision]).to eq(baseline[:revision])
      expect(conversation.reload.label_list).to contain_exactly('intent-product-details', 'collaboration-pending')
      expect(conversation.status).to eq('open')
      expect(conversation.snoozed_until).to be_nil
      expect(account.labels.find_by!(title: 'collaboration-pending').show_on_sidebar).to be true
      queue.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: false)
      expect(conversation.reload.label_list).to eq(['intent-product-details'])
    end

    it 'does not touch the conversation when accepted membership is already projected' do
      conversation.add_labels(['collaboration-pending'])
      baseline = queue.show(conversation.reload.display_id)[:conversation]
      before = conversation.reload.updated_at
      travel_to(as_of + 1.day) do
        queue.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: true)
      end
      expect(conversation.reload.updated_at).to eq(before)
    end

    it 'rejects stale full judgments after a new message without changing labels' do
      baseline = queue.show(conversation.reload.display_id)[:conversation]
      create(:message, conversation: conversation, message_type: :incoming, created_at: start)
      expect do
        queue.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: true)
      end.to(raise_error { |error| expect(error.class.name).to eq('Umi::Funnel::OperatorQueue::StaleRevision') })
      expect(conversation.reload.label_list).to be_empty
    end

    it 'rechecks messages arriving between request initialization and acquiring the projection lock' do
      travel_to(as_of) do
        writer = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start)
        baseline = writer.show(conversation.reload.display_id)[:conversation]
        travel 1.second
        create(:message, conversation: conversation, message_type: :incoming)
        expect do
          writer.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: true)
        end.to(raise_error { |error| expect(error.class.name).to eq('Umi::Funnel::OperatorQueue::StaleRevision') })
      end
      expect(conversation.reload.label_list).to be_empty
    end

    it 'never allows a projection-only revision to add or clear an active obligation' do
      conversation.add_labels(['collaboration-pending'])
      state = queue.collaboration_projection(conversation.reload.display_id)[:projection]
      [false, true].each do |membership|
        expect do
          queue.project_collaboration(conversation.display_id, expected_revision: state[:projection_revision], member: membership)
        end.to(raise_error { |error| expect(error.class.name).to eq('Umi::Funnel::OperatorQueue::StaleRevision') })
      end
      expect(conversation.reload.label_list).to include('collaboration-pending')
    end

    it 'retains resolved full-context eligibility for a due accepted follow-up' do
      create(:message, conversation: conversation, message_type: :outgoing, private: true, content: 'Follow up tomorrow', created_at: start)
      travel_to(start + 1.minute) { conversation.update!(status: :resolved) }
      baseline = queue.show(conversation.reload.display_id)[:conversation]
      result = queue.project_collaboration(conversation.display_id, expected_revision: baseline[:revision], member: true)
      expect(result[:projection]).to include(member: true, status: 'resolved', excluded: false)
      expect(conversation.reload.status).to eq('resolved')
    end

    %w[spam redacted snoozed inactive].each do |reason|
      it "removes only the owned label on authoritative #{reason} exclusion without an AI judgment" do
        conversation.add_labels(%w[collaboration-pending intent-product-details])
        case reason
        when 'spam' then conversation.reload.add_labels(['spam'])
        when 'redacted' then conversation.contact.update!(additional_attributes: { umi_profile_redacted: true })
        when 'snoozed' then conversation.update!(status: :snoozed, snoozed_until: as_of + 1.day)
        when 'inactive' then conversation.update!(inbox: create(:inbox, account: account))
        end
        before = conversation.reload.attributes.slice('status', 'snoozed_until')
        state = queue.collaboration_projection(conversation.display_id)[:projection]
        expect(state).to include(excluded: true, exclusion_reason: reason, member: true)
        expect(state).not_to have_key(:messages)
        result = queue.project_collaboration(conversation.display_id, expected_revision: state[:projection_revision], member: false)
        expect(result[:projection][:member]).to be false
        expect(conversation.reload.label_list).to include('intent-product-details')
        expect(conversation.attributes.slice('status', 'snoozed_until')).to eq(before)
      end
    end

    it 'rejects an excluded-state removal after the conversation becomes active again' do
      conversation.update!(status: :snoozed, snoozed_until: as_of + 1.day)
      conversation.add_labels(['collaboration-pending'])
      state = queue.collaboration_projection(conversation.reload.display_id)[:projection]
      conversation.update!(status: :open)
      expect do
        queue.project_collaboration(conversation.display_id, expected_revision: state[:projection_revision], member: false)
      end.to(raise_error { |error| expect(error.class.name).to eq('Umi::Funnel::OperatorQueue::StaleRevision') })
      expect(conversation.reload.label_list).to include('collaboration-pending')
    end

    it 'does not disclose or change another account through its projection endpoints' do
      other = create(:conversation)
      other.update!(display_id: 123_456)
      expect { queue.collaboration_projection(other.reload.display_id) }.to raise_error(ActiveRecord::RecordNotFound)
      expect do
        queue.project_collaboration(other.display_id, expected_revision: 'anything', member: false)
      end.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  it 'keeps the 20:55 burst timer through snooze, private, automated, failed and bot replies until 09:05' do
    first = create(:message, conversation: conversation, message_type: :incoming, created_at: start, content: 'Private customer text')
    create(:message, conversation: conversation, message_type: :incoming, created_at: start + 1.minute)
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, private: true, created_at: start + 2.minutes)
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, status: :failed, created_at: start + 3.minutes)
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent,
                     content_attributes: { automation_rule_id: 1 }, created_at: start + 4.minutes)
    create(:message, conversation: conversation, message_type: :outgoing, sender: create(:agent_bot), created_at: start + 5.minutes)
    conversation.update!(status: :snoozed, snoozed_until: as_of + 1.day)
    result = queue.index
    expect(result[:conversations].sole[:waiting]).to include(message_id: first.id, business_seconds: 600, first_response: true)
    expect(result[:business_open]).to be true
    expect(result.to_json).not_to include('Private customer text', conversation.contact.email)
  end

  it 'stops resolved reminders before asynchronous reporting arrives and keeps the full history' do
    incoming = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    travel_to(start + 1.minute) { conversation.update!(status: :resolved) }
    expect(ReportingEvent.where(conversation_id: conversation.id, name: 'conversation_resolved')).to be_empty

    row = queue.show(conversation.reload.display_id)[:conversation]
    expect(row).to include(status: 'resolved', waiting: nil, resolved_at: (start + 1.minute).utc.iso8601(6),
                           resolved_message_id: incoming.id)
    expect(row[:messages].pluck(:id)).to include(incoming.id)
  end

  it 'does not restart an old unanswered timer after reopening but accepts a new message in the resolution second' do
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, created_at: start - 1.minute)
    old = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    travel_to(start) { conversation.update!(status: :resolved) }
    conversation.update!(status: :open)
    expect(queue.index[:conversations].sole[:waiting]).to be_nil

    fresh = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    row = queue.show(conversation.reload.display_id)[:conversation]
    expect(row[:waiting]).to include(message_id: fresh.id, first_response: false)
    expect(row[:resolved_message_id]).to eq(old.id)
    expect(row[:messages].pluck(:id)).to include(old.id, fresh.id)
  end

  it 'uses the latest account-scoped historical resolution no later than the snapshot' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    ReportingEvent.create!(account_id: account.id, conversation_id: conversation.id, name: 'conversation_resolved', value: 1,
                           event_end_time: start + 1.minute)
    baseline = queue.index[:conversations].sole
    expect(baseline).to include(waiting: nil, resolved_at: (start + 1.minute).utc.iso8601(6), resolved_message_id: nil)
    ReportingEvent.create!(account_id: account.id, conversation_id: conversation.id, name: 'conversation_resolved', value: 1,
                           event_end_time: as_of + 1.minute)
    ReportingEvent.create!(account_id: create(:account).id, conversation_id: conversation.id, name: 'conversation_resolved', value: 1,
                           event_end_time: start + 3.minutes)
    fresh = create(:message, conversation: conversation, message_type: :incoming, created_at: start + 2.minutes)
    expect(queue.index[:conversations].sole[:waiting]).to include(message_id: fresh.id)
    ReportingEvent.create!(account_id: account.id, conversation_id: conversation.id, name: 'conversation_resolved', value: 1,
                           event_end_time: start + 4.minutes)
    closed = queue.index[:conversations].sole
    expect(closed[:waiting]).to be_nil
    expect(closed[:revision]).not_to eq(baseline[:revision])
  end

  it 'keeps the synchronous message boundary when delayed reporting timestamps the next second' do
    old = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    travel_to(start) { conversation.update!(status: :resolved) }
    conversation.update!(status: :open)
    fresh = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    ReportingEvent.create!(account_id: account.id, conversation_id: conversation.id, name: 'conversation_resolved', value: 1,
                           event_end_time: start + 1.second)
    row = queue.index[:conversations].sole
    expect(row[:resolved_message_id]).to eq(old.id)
    expect(row[:waiting]).to include(message_id: fresh.id)
  end

  it 'falls back to a historical boundary when the synchronous stamp is later than the snapshot' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    ReportingEvent.create!(account_id: account.id, conversation_id: conversation.id, name: 'conversation_resolved', value: 1,
                           event_end_time: start + 1.minute)
    travel_to(as_of + 1.minute) { conversation.update!(status: :resolved) }
    expect(queue.index[:conversations].sole).to include(waiting: nil, resolved_message_id: nil,
                                                        resolved_at: (start + 1.minute).utc.iso8601(6))
  end

  it 'preserves the current resolution boundary when a stale customer projection reopens the chat' do
    with_modified_env UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
      incoming = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
      travel_to(start) { conversation.update!(status: :resolved) }
      stale = Conversation.find(conversation.id)
      conversation.update!(status: :open)
      travel_to(start + 1.minute) { conversation.update!(status: :resolved) }
      stale.update!(status: :open, additional_attributes: stale.additional_attributes.merge('operator_setting' => 'retained'))
      row = queue.index[:conversations].sole
      expect(row).to include(waiting: nil, resolved_at: (start + 1.minute).utc.iso8601(6), resolved_message_id: incoming.id)
      expect(conversation.reload.additional_attributes['operator_setting']).to eq('retained')
    end
  end

  it 'keeps a no-reply evidence key stable through sync changes but invalidates new or edited incoming content' do
    incoming = create(:message, conversation: conversation, message_type: :incoming, created_at: start, content: 'Thanks!')
    first = queue.index[:conversations].sole
    expect(first[:waiting][:evidence_key]).to match(/\A[0-9a-f]{64}\z/)
    conversation.contact.update!(additional_attributes: { umi_klaviyo_sync: { payment_snapshot_at: as_of.iso8601 } })
    synced = queue.index[:conversations].sole
    expect(synced[:revision]).not_to eq(first[:revision])
    expect(synced[:waiting][:evidence_key]).to eq(first[:waiting][:evidence_key])
    incoming.update!(content: 'Thanks! Can you change the address?')
    edited = queue.index[:conversations].sole
    expect(edited[:waiting][:evidence_key]).not_to eq(first[:waiting][:evidence_key])
    create(:message, conversation: conversation, message_type: :incoming, created_at: start + 1.minute, content: 'Please confirm')
    expect(queue.index[:conversations].sole[:waiting][:evidence_key]).not_to eq(edited[:waiting][:evidence_key])
  end

  it 'starts an overnight message at zero and reaches ten minutes at 09:10 every day' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: Time.iso8601('2026-10-03T16:00:00Z'))
    result = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start, as_of: Time.iso8601('2026-10-04T02:10:00Z')).index
    expect(result[:conversations].sole[:waiting][:business_seconds]).to eq(600)
    expect(Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start, as_of: start + 5.minutes).index[:business_open]).to be false
  end

  it 'keeps old unanswered history available without activating reminders or carrying its timer into a resumed chat' do
    old = create(:message, conversation: conversation, message_type: :incoming, created_at: start - 90.days)
    expect(queue.index[:conversations].sole).to include(active_since: nil, waiting: nil)
    fresh = create(:message, conversation: conversation, message_type: :incoming, created_at: as_of - 2.minutes)
    row = queue.show(conversation.reload.display_id)[:conversation]
    expect(row).to include(active_since: fresh.created_at.utc.iso8601(6), waiting: include(message_id: fresh.id, business_seconds: 120))
    expect(row[:messages].pluck(:id)).to include(old.id, fresh.id)
  end

  it 'does not reactivate history through private notes, bots, automation, recovered messages, views or labels' do
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, private: true, created_at: start)
    create(:message, conversation: conversation, message_type: :outgoing, sender: create(:agent_bot), created_at: start)
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent,
                     content_attributes: { automation_rule_id: 1 }, created_at: start)
    create(:message, conversation: conversation, message_type: :incoming, created_at: start,
                     content_attributes: { umi_recovered: true })
    create(:message, conversation: conversation, message_type: :incoming, created_at: start,
                     content_attributes: { deleted: true })
    conversation.update!(label_list: ['support-size'], agent_last_seen_at: as_of)
    expect(queue.index[:conversations].sole[:active_since]).to be_nil
  end

  %i[sent failed].each do |delivery|
    it "reactivates an old chat on a #{delivery} public human message without inventing an incoming timer" do
      create(:message, conversation: conversation, message_type: :incoming, created_at: start - 1.day)
      create(:message, conversation: conversation, message_type: :outgoing, sender: agent, status: delivery, created_at: start)
      expect(queue.index[:conversations].sole).to include(active_since: start.utc.iso8601(6), waiting: nil)
    end
  end

  it 'invalidates cached decisions when the activation boundary changes and preserves prior reply history' do
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, created_at: start - 1.day)
    create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    original = queue.index[:conversations].sole
    later = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start + 1.second, as_of: as_of).index[:conversations].sole
    expect(original[:waiting][:first_response]).to be false
    expect(later[:revision]).not_to eq(original[:revision])
    expect(later).to include(active_since: nil, waiting: nil)
  end

  it 'counts long waits using full business days plus the first and last partial days' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    finish = start + 3650.days + 12.hours + 10.minutes
    result = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start, as_of: finish).index
    expect(result[:conversations].sole[:waiting][:business_seconds]).to eq((3650 * 43_200) + 600)
  end

  [
    ['2026-10-01T00:00:00Z', '2026-10-01T01:59:59Z', 0],
    ['2026-10-01T00:00:00Z', '2026-10-01T16:00:00Z', 43_200],
    ['2026-10-01T15:00:00Z', '2026-10-01T16:00:00Z', 0],
    ['2026-10-01T15:00:00Z', '2026-10-02T01:59:59Z', 0]
  ].each do |incoming_at, checked_at, expected|
    it "counts #{expected} working seconds between #{incoming_at} and #{checked_at}" do
      incoming = Time.iso8601(incoming_at)
      create(:message, conversation: conversation, message_type: :incoming, created_at: incoming)
      result = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: incoming, as_of: Time.iso8601(checked_at)).index
      expect(result[:conversations].sole[:waiting][:business_seconds]).to eq(expected)
    end
  end

  it 'ends a factual wait on even a partial successful human reply and gives the next burst a new identity' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    reply = create(:message, conversation: conversation, message_type: :outgoing, sender: agent, created_at: start + 1.minute,
                             content: 'Here is one answer; I will check the other question')
    expect(queue.index[:conversations].sole[:waiting]).to be_nil
    next_message = create(:message, conversation: conversation, message_type: :incoming, created_at: start + 2.minutes)
    expect(queue.index[:conversations].sole[:waiting]).to include(message_id: next_message.id, first_response: false)
    expect(queue.show(conversation.reload.display_id)[:conversation][:messages].pluck(:id)).to include(reply.id)
  end

  it 'makes recovered chronology explicit but allows a fresh wait after a verified human reply' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start - 1.day,
                     content_attributes: { umi_recovered: true })
    expect(queue.index[:conversations].sole).to include(chronology: 'unverifiable', waiting: nil)
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, created_at: start - 1.hour)
    fresh = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    expect(queue.index[:conversations].sole).to include(chronology: 'available', waiting: include(message_id: fresh.id, business_seconds: 600))
  end

  it 'keeps the live waiting timer when recovered incoming history arrives later' do
    live = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    create(:message, conversation: conversation, message_type: :incoming, created_at: start + 1.minute,
                     content_attributes: { umi_recovered: true })
    expect(queue.index[:conversations].sole).to include(chronology: 'available', waiting: include(message_id: live.id, business_seconds: 600))
  end

  it 'starts a new verifiable lower bound after recovered incoming history without requiring a human reply' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start - 1.minute,
                     content_attributes: { umi_recovered: true })
    live = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    expect(queue.index[:conversations].sole).to include(chronology: 'available', waiting: include(message_id: live.id, business_seconds: 600))
  end

  it 'does not carry a live timer across a recovered human reply but accepts the next live incoming message' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start - 2.minutes)
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, created_at: start - 1.minute,
                     content_attributes: { umi_recovered: true })
    expect(queue.index[:conversations].sole).to include(chronology: 'unverifiable', waiting: nil)
    live = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    expect(queue.index[:conversations].sole).to include(chronology: 'available', waiting: include(message_id: live.id, first_response: false))
  end

  it 'keeps live waiting through recovered bot, private and failed messages' do
    live = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    create(:message, conversation: conversation, message_type: :outgoing, sender: create(:agent_bot), created_at: start + 1.minute,
                     content_attributes: { umi_recovered: true })
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, private: true, created_at: start + 2.minutes,
                     content_attributes: { umi_recovered: true })
    create(:message, conversation: conversation, message_type: :outgoing, sender: agent, status: :failed, created_at: start + 3.minutes,
                     content_attributes: { umi_recovered: true })
    expect(queue.index[:conversations].sole).to include(chronology: 'available', waiting: include(message_id: live.id))
  end

  it 'retains support and old unresolved backlog, but excludes spam and erased contacts from list and detail' do
    conversation.project_umi_sales_status!('not_sales')
    expect(queue.index[:conversations].sole[:sales_status]).to eq('not_sales')
    conversation.update!(label_list: ['spam'])
    expect(queue.index[:conversations]).to be_empty
    expect { queue.show(conversation.reload.display_id) }.to raise_error(ActiveRecord::RecordNotFound)
    conversation.update!(label_list: [])
    conversation.contact.update!(additional_attributes: { umi_profile_redacted: true })
    expect(queue.index[:conversations]).to be_empty
    expect { queue.show(conversation.reload.display_id) }.to raise_error(ActiveRecord::RecordNotFound)
  end

  it 'includes recently resolved promises but excludes resolved conversations predating activation' do
    conversation.update!(status: :resolved)
    conversation.update!(updated_at: start - 1.second)
    expect(queue.index[:conversations]).to be_empty
    conversation.update!(updated_at: start)
    expect(queue.index[:conversations].sole[:status]).to eq('resolved')
  end

  it 'returns complete private and public history, omits deleted content and changes revision on edits and deletion' do
    messages = Array.new(55) do |index|
      create(:message, conversation: conversation, message_type: :incoming, content: "History #{index}", created_at: start - index.minutes)
    end
    note = create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: agent, content: 'Promise', created_at: start)
    detail = queue.show(conversation.reload.display_id)[:conversation]
    expect(detail[:messages].size).to eq(56)
    expect(detail[:revision]).to eq(queue.index[:conversations].sole[:revision])
    note.update!(content: 'Changed promise')
    edited = queue.show(conversation.reload.display_id)[:conversation]
    expect(edited[:revision]).not_to eq(detail[:revision])
    messages.first.update!(content_attributes: { deleted: true })
    deleted = queue.show(conversation.reload.display_id)[:conversation]
    expect(deleted[:messages].pluck(:id)).not_to include(messages.first.id)
    expect(deleted[:revision]).not_to eq(edited[:revision])
    note.destroy!
    expect(queue.index[:conversations].sole[:revision]).not_to eq(deleted[:revision])
  end

  it 'binds contact facts, sync freshness, assignment and attachment changes to the revision' do
    message = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    revision = queue.index[:conversations].sole[:revision]
    conversation.contact.update!(custom_attributes: { umi_vip: 'yes' })
    detail = queue.show(conversation.reload.display_id)[:conversation]
    expect(detail[:customer][:facts]).to include('umi_vip' => 'yes')
    expect(detail[:revision]).not_to eq(revision)
    conversation.contact.update!(additional_attributes: { umi_klaviyo_sync: { status: 'stale' } })
    synced = queue.index[:conversations].sole[:revision]
    expect(synced).not_to eq(detail[:revision])
    conversation.update!(assignee: agent)
    assigned = queue.index[:conversations].sole
    expect(assigned[:assignee_name]).to eq(agent.name)
    expect(assigned[:revision]).not_to eq(synced)
    Attachment.create!(message: message, account: account, file_type: :image)
    expect(queue.index[:conversations].sole[:revision]).not_to eq(assigned[:revision])
  end

  it 'does not invalidate analysis when an operator views the chat or a read receipt arrives' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    reply = create(:message, conversation: conversation, message_type: :outgoing, sender: agent, status: :sent, created_at: start + 1.minute)
    detail = queue.show(conversation.reload.display_id)[:conversation]
    conversation.update!(agent_last_seen_at: as_of, updated_at: as_of)
    conversation.contact.update!(last_activity_at: as_of, updated_at: as_of)
    reply.update!(status: :read, updated_at: as_of)
    observed = queue.show(conversation.display_id)[:conversation]
    expect(observed[:revision]).to eq(detail[:revision])
    expect(observed[:messages]).to eq(detail[:messages])
  end

  it 'invalidates analysis when a resolved identity changes to another customer profile' do
    conversation.contact.update!(additional_attributes: { umi_klaviyo_profile_id: 'profile-one' })
    before = queue.index[:conversations].sole[:revision]
    conversation.contact.update!(additional_attributes: { umi_klaviyo_profile_id: 'profile-two' })
    expect(queue.index[:conversations].sole[:revision]).not_to eq(before)
  end

  it 'binds failed delivery and visibility changes to the revision and factual wait' do
    incoming = create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    reply = create(:message, conversation: conversation, message_type: :outgoing, sender: agent, status: :sent, created_at: start + 1.minute)
    before = queue.index[:conversations].sole[:revision]
    reply.update!(status: :failed)
    failed = queue.index[:conversations].sole
    expect(failed[:revision]).not_to eq(before)
    expect(failed[:waiting][:message_id]).to eq(incoming.id)
    reply.update!(private: true)
    expect(queue.index[:conversations].sole[:revision]).not_to eq(failed[:revision])
  end

  it 'returns attachment-only content as a string and excludes failed replies from factual completion' do
    incoming = create(:message, conversation: conversation, message_type: :incoming, content: nil, created_at: start)
    Attachment.create!(message: incoming, account: account, file_type: :image)
    failed = create(:message, conversation: conversation, message_type: :outgoing, sender: agent, status: :failed,
                              content: 'Not actually delivered', created_at: start + 1.minute)
    detail = queue.show(conversation.reload.display_id)[:conversation]
    serialized = JSON.parse(detail.to_json)
    expect(serialized['messages'].find { |row| row['id'] == incoming.id }).to include('content' => '', 'attachment_types' => ['image'])
    expect(serialized['messages'].find { |row| row['id'] == failed.id }).to include('delivery_status' => 'failed', 'human' => true)
    expect(serialized['waiting']['message_id']).to eq(incoming.id)
  end

  it 'includes labelled persisted commerce facts and changes revision when reconciliation changes' do
    link = Umi::ShopifyOrderAttribution.create!(account: account, conversation_id: conversation.id, contact_id: conversation.contact_id,
                                                shop_domain: 'example.myshopify.com', shopify_order_id: '1001', source: 'operator',
                                                attribution_state: 'verified', shopify_order_name: '#1001')
    state = Umi::ShopifyOrderFinancialState.create!(account: account, shop_domain: link.shop_domain, shopify_order_id: link.shopify_order_id,
                                                    reconciliation_requested_at: start, reconciled_at: start,
                                                    snapshot: { classification: 'paid', currency: 'THB', captured: '1000.00' })
    detail = queue.show(conversation.reload.display_id)[:conversation]
    expect(detail[:commerce][:basis]).to eq('persisted_shopify_reconciliation_not_live_verification')
    expect(detail[:commerce][:orders].sole[:payment][:facts]).to include('classification' => 'paid')
    state.update!(snapshot: { classification: 'refunded', currency: 'THB', captured: '1000.00', refunded: '1000.00' })
    expect(queue.index[:conversations].sole[:revision]).not_to eq(detail[:revision])
    state.update!(redacted_at: as_of, snapshot: {})
    expect(queue.show(conversation.reload.display_id)[:conversation][:commerce][:orders].sole[:payment]).to be_nil
  end

  it 'does not transfer embedded email bodies or treat service notifications as unanswered customer work' do
    email_inbox = create(:inbox, :with_email, account: account)
    email_conversation = create(:conversation, account: account, inbox: email_inbox)
    create(:message, conversation: email_conversation, inbox: email_inbox, message_type: :incoming, content_type: :incoming_email,
                     created_at: start, content_attributes: { email: { auto_reply: true, text_content: { full: 'Embedded private text' } } })
    with_modified_env UMI_FUNNEL_CLASSIFIER_INBOX_IDS: email_inbox.id.to_s do
      email_queue = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start, as_of: as_of)
      expect(email_queue.index[:conversations].sole[:waiting]).to be_nil
      expect(email_queue.index[:conversations].sole[:active_since]).to be_nil
      expect(email_queue.instance_variable_get(:@messages).values.flatten.sole.content_attributes.to_json).not_to include('Embedded private text')
    end
  end

  it 'exposes automatic email replies and invalidates weekly analysis when that fact changes' do
    email_inbox = create(:inbox, :with_email, account: account)
    email_conversation = create(:conversation, account: account, inbox: email_inbox)
    message = create(:message, conversation: email_conversation, inbox: email_inbox, message_type: :incoming, content_type: :incoming_email,
                               created_at: start, content_attributes: { email: { auto_reply: true } })
    with_modified_env UMI_FUNNEL_CLASSIFIER_INBOX_IDS: email_inbox.id.to_s do
      email_queue = Umi::Funnel::OperatorQueue.new(account_id: account.id, since: start, as_of: as_of)
      before = email_queue.show(email_conversation.reload.display_id)[:conversation]
      expect(JSON.parse(before.to_json)['messages'].sole).to include('id' => message.id, 'auto_reply' => true)
      expect(before).to include(active_since: nil, waiting: nil)

      message.update!(content_attributes: { email: { auto_reply: false } })
      after = email_queue.show(email_conversation.display_id)[:conversation]
      expect(JSON.parse(after.to_json)['messages'].sole).to include('auto_reply' => false)
      expect(after[:revision]).not_to eq(before[:revision])
      expect(after[:revision]).to eq(email_queue.index[:conversations].sole[:revision])
      expect(after[:waiting]).to include(message_id: message.id)
    end
  end

  it 'exposes false automatic-email flags for ordinary messages using the native predicate' do
    create(:message, conversation: conversation, message_type: :incoming, created_at: start)
    create(:message, conversation: conversation, message_type: :incoming, created_at: start + 1.minute,
                     content_attributes: { email: { auto_reply: true } })
    messages = JSON.parse(queue.show(conversation.reload.display_id).to_json).dig('conversation', 'messages')
    expect(messages.pluck('auto_reply')).to eq([false, false])
  end

  it 'does not skip a candidate when an earlier row leaves scope between keyset pages' do
    create_list(:conversation, 51, account: account, inbox: inbox)
    first = queue.index
    Conversation.find(first[:conversations].first[:id]).update!(label_list: ['spam'])
    second = queue.index(after_id: first[:next_after_id], through_id: first[:through_id])
    expect(first[:conversations].size).to eq(50)
    expect(first[:next_after_id]).to eq(first[:conversations].last[:id])
    expect(second[:conversations].size).to eq(1)
    expect(second[:next_after_id]).to be_nil
    expect(first[:conversations].pluck(:id) & second[:conversations].pluck(:id)).to be_empty
  end

  # The Shumabit bridge posts unsent reply drafts as private notes through the same User account staff also use.
  # A draft is a suggestion: it must never reach the reminder consumers as staff evidence, a promise or a schedule.
  describe 'Shumabit draft notes' do
    let(:bridge) { create(:user, account: account) }
    let!(:incoming) { create(:message, conversation: conversation, message_type: :incoming, content: 'Can you ship today?', created_at: start) }
    let(:draft_marker) { { source_message_id: incoming.id, policy_version: 'draft-v1' } }

    around do |example|
      with_modified_env(UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s) { example.run }
    end

    it 'does not export an unsent draft as a human message, a revision change or a factual reply', :aggregate_failures do
      before = queue.show(conversation.reload.display_id)[:conversation]
      create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: bridge, created_at: start + 1.minute,
                       content: "Shumabit draft — review before sending:\nWe will ship it tomorrow.",
                       content_attributes: { shumabit_bridge: true, shumabit_draft: draft_marker })
      detail = queue.show(conversation.display_id)[:conversation]
      expect(detail[:messages].pluck(:id)).to eq([incoming.id])
      expect(detail[:revision]).to eq(before[:revision])
      expect(queue.index[:conversations].sole[:revision]).to eq(before[:revision])
      expect(detail[:waiting]).to eq(before[:waiting])
      expect(detail[:waiting]).to include(message_id: incoming.id)
    end

    it 'excludes every draft-path note shape: discovery, staff-review-only and assist outcomes' do
      [{ shumabit_draft: draft_marker, shumabit_discovery_suggestion: true },
       { shumabit_draft: draft_marker.merge(contract: 'assist-v1', outcome: 'needs_staff', covered_after: 0, covered_through: incoming.id) },
       { shumabit_draft: draft_marker }].each_with_index do |attributes, index|
        create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: bridge, created_at: start + index.minutes,
                         content: "Shumabit — staff review only\nCheck stock #{index}",
                         content_attributes: attributes.merge(shumabit_bridge: true))
      end
      expect(queue.show(conversation.reload.display_id)[:conversation][:messages].pluck(:id)).to eq([incoming.id])
    end

    it 'omits bridge companions from staff evidence and analysis revisions', :aggregate_failures do
      before = queue.show(conversation.reload.display_id)[:conversation]
      { translation: 'Translation (EN)', staff: 'Note for staff' }.each do |kind, content|
        create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: bridge, created_at: start + 1.minute,
                         content: content, content_attributes: { shumabit_bridge: { version: 1, companion: true, kind: kind, row_key: '1:2' } })
      end
      detail = queue.show(conversation.display_id)[:conversation]
      expect(detail[:messages].pluck(:id)).to eq([incoming.id])
      expect(detail[:revision]).to eq(before[:revision])
      expect(queue.index[:conversations].sole[:revision]).to eq(before[:revision])
    end

    it 'keeps genuine staff notes, mention answers and receipts from the same shared user as human evidence' do
      before = queue.show(conversation.reload.display_id)[:conversation][:revision]
      markers = [{}, { shumabit_bridge: true }, { shumabit_bridge: true, shumabit_commerce: { source_message_id: incoming.id } },
                 { shumabit_bridge: { companion: false } }, { shumabit_bridge: { companion: 'true' } }]
      notes = markers.map do |attributes|
        create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: bridge, created_at: start + 1.minute,
                         content: 'Courier booked for tomorrow', content_attributes: attributes)
      end
      detail = queue.show(conversation.display_id)[:conversation]
      expect(detail[:messages].pluck(:id)).to eq([incoming.id] + notes.map(&:id))
      expect(detail[:messages].drop(1)).to all(include(private: true, direction: 'outgoing', human: true))
      expect(detail[:revision]).not_to eq(before)
    end

    it 'keeps a draft marker that is not a private note posted by the bridge user with an object marker' do
      agent_note = create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: agent, created_at: start + 1.minute,
                                    content: 'Copied draft', content_attributes: { shumabit_bridge: true, shumabit_draft: draft_marker })
      scalar_marker = create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: bridge,
                                       created_at: start + 2.minutes, content: 'Scalar',
                                       content_attributes: { shumabit_bridge: true, shumabit_draft: 'draft-v1' })
      unbridged = create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: bridge, created_at: start + 3.minutes,
                                   content: 'Unbridged', content_attributes: { shumabit_draft: draft_marker })
      public_reply = create(:message, conversation: conversation, message_type: :outgoing, sender: bridge, created_at: start + 4.minutes,
                                      content: 'Sent reply', content_attributes: { shumabit_bridge: true, shumabit_draft: draft_marker })
      bot_note = create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: create(:agent_bot, id: bridge.id),
                                  created_at: start + 5.minutes, content: 'Bot note',
                                  content_attributes: { shumabit_bridge: true, shumabit_draft: draft_marker })
      kept = [incoming, agent_note, scalar_marker, unbridged, public_reply, bot_note].map(&:id)
      expect(queue.show(conversation.reload.display_id)[:conversation][:messages].pluck(:id)).to eq(kept)
    end

    it 'excludes nothing when the bridge user is not configured' do
      draft = create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: bridge, created_at: start + 1.minute,
                               content: 'Draft', content_attributes: { shumabit_bridge: true, shumabit_draft: draft_marker })
      with_modified_env UMI_COMMERCE_BRIDGE_USER_ID: nil do
        expect(queue.show(conversation.reload.display_id)[:conversation][:messages].pluck(:id)).to eq([incoming.id, draft.id])
      end
    end

    it 'projects only the draft facts, never marker content' do
      create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: bridge, created_at: start + 1.minute,
                       content: 'Draft', content_attributes: { shumabit_bridge: true, shumabit_draft: draft_marker })
      queue.show(conversation.reload.display_id)
      projected = queue.instance_variable_get(:@messages).values.flatten.map(&:content_attributes)
      expect(projected.to_json).not_to include('draft-v1')
      expect(projected.map { |attributes| attributes['shumabit_draft_object'] == true }).to eq([false, true])
    end

    # The bridge user can change over time: a draft is hidden only when its author was the bridge in the draft's second,
    # so a user's own notes from the time it was not the bridge stay staff evidence.
    context 'with bridge author intervals' do
      let(:old_bridge) { create(:user, account: account) }
      let(:fence) { start + 30.minutes }
      let(:note) do
        lambda do |sender, at|
          create(:message, conversation: conversation, message_type: :outgoing, private: true, sender: sender, created_at: at,
                           content: 'Shumabit draft', content_attributes: { shumabit_bridge: true, shumabit_draft: draft_marker })
        end
      end
      let(:shown) { -> { queue.show(conversation.reload.display_id)[:conversation][:messages].pluck(:id) } }

      it 'hides the drafts of whoever was the bridge after a cutover and keeps the same notes by anyone else' do
        note.call(old_bridge, fence - 0.4)
        note.call(bridge, fence + 0.2)
        kept = [note.call(bridge, fence - 0.4), note.call(old_bridge, fence + 0.2), note.call(old_bridge, fence + 5.minutes),
                note.call(agent, fence - 0.4), note.call(agent, fence + 0.2)]
        value = "#{old_bridge.id}@..#{fence.utc.iso8601},#{bridge.id}@#{fence.utc.iso8601}../linked"
        with_modified_env UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: value do
          expect(shown.call).to match_array([incoming.id] + kept.map(&:id))
        end
      end

      it 'after a rollback keeps the earlier user own notes from the dedicated user interval and hides that user drafts' do
        rollback = fence + 30.minutes
        note.call(old_bridge, fence - 0.4)
        note.call(bridge, fence + 0.2)
        note.call(bridge, rollback - 0.4)
        note.call(old_bridge, rollback + 0.2)
        kept = [note.call(old_bridge, fence + 0.2), note.call(old_bridge, rollback - 0.4), note.call(bridge, rollback + 0.2),
                note.call(agent, fence + 0.2)]
        value = "#{old_bridge.id}@..#{fence.utc.iso8601},#{bridge.id}@#{fence.utc.iso8601}..#{rollback.utc.iso8601}/linked," \
                "#{old_bridge.id}@#{rollback.utc.iso8601}.."
        with_modified_env UMI_COMMERCE_BRIDGE_USER_ID: old_bridge.id.to_s, UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: value do
          expect(shown.call).to match_array([incoming.id] + kept.map(&:id))
        end
      end

      it 'hides no note when the setting is malformed, and warns once per export' do
        allow(Rails.logger).to receive(:warn)
        drafts = [note.call(old_bridge, fence - 0.4), note.call(bridge, fence + 0.2)]
        value = "#{old_bridge.id}@..#{fence.utc.iso8601},#{bridge.id}@#{fence.utc.iso8601}..#{(fence + 30.minutes).utc.iso8601}"
        with_modified_env UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: value do
          expect(shown.call).to match_array([incoming.id] + drafts.map(&:id))
        end
        expect(Rails.logger).to have_received(:warn).with(a_string_including('UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS')).once
      end
    end
  end
end
