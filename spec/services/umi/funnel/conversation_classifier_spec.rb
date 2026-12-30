# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Automatic conversation classification' do # rubocop:disable RSpec/DescribeClass
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:message) do
    create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Can I reserve this dress for fitting?',
                     created_at: 1.minute.ago)
  end
  let(:decision) do
    { 'status' => 'qualified', 'topics' => [{ 'label' => 'intent-ready-to-order', 'evidence_message_ids' => [message.id] }],
      'roles' => [], 'reason' => 'Requested a fitting reservation',
      'evidence_message_ids' => [message.id], 'collaboration_offer' => '' }
  end

  around do |example|
    with_modified_env UMI_FUNNEL_ACCOUNT_IDS: account.id.to_s, UMI_FUNNEL_STARTED_AT: 2.days.ago.utc.iso8601,
                      UMI_FUNNEL_CLASSIFIER_MODE: 'shadow', UMI_FUNNEL_CLASSIFIER_INBOX_IDS: conversation.inbox_id.to_s,
                      UMI_FUNNEL_CLASSIFIER_AUTO_STARTED_AT: 1.day.ago.utc.iso8601,
                      UMI_FUNNEL_CLASSIFIER_MODEL: 'gpt-6-sol', UMI_FUNNEL_CLASSIFIER_INPUT_MAX_BYTES: '500000',
                      UMI_FUNNEL_CLASSIFIER_API_BASE: 'https://proxy.example.test/v1' do
      with_modified_env UMI_FUNNEL_CLASSIFIER_ACCEPTED_CONFIGURATION: Umi::Funnel::ClassificationClient.configuration_digest do
        example.run
      end
    end
  end

  it 'records shadow classification without changing status or creating a positive outcome' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)

    Umi::Funnel::ConversationClassifier.new(conversation).perform

    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified')).to be_empty
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload).to include('outcome' => 'shadow')
  end

  it 'automatically qualifies new buying evidence once and preserves unrelated labels' do
    Umi::Funnel::EventRecorder.capture_message(message)
    conversation.update!(label_list: ['source-paid-ads'])
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      2.times { Umi::Funnel::ConversationClassifier.new(conversation).perform }
    end

    expect(conversation.reload.custom_attributes['umi_sales_status']).to eq('qualified')
    expect(conversation.label_list).to include('source-paid-ads', 'intent-ready-to-order', 'lead-qualified')
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified').count).to eq(1)
    expect(Umi::ConversionDelivery.count).to eq(2)
    expect(client).to have_received(:classify).once
  end

  it 'provisions recruitment as a conversation label without a customer role' do
    Umi::Funnel::Configuration.provision_customer_context!(account)

    expect(account.labels.pluck(:title)).to include('recruitment')
    expect(Umi::Funnel::Configuration::ROLES.values).not_to include('recruitment')
  end

  it 'labels an organic vacancy enquiry as recruitment without assigning customer roles or creating conversions' do
    enquiry = create(:message, conversation: conversation, account: account, message_type: :incoming,
                               content: 'Are you hiring? How can I apply?', created_at: 1.minute.ago)
    result = { 'status' => 'not_sales', 'topics' => [{ 'label' => 'recruitment', 'evidence_message_ids' => [enquiry.id] }],
               'roles' => [], 'reason' => 'Job application enquiry', 'evidence_message_ids' => [enquiry.id], 'collaboration_offer' => '' }
    client = instance_double(Umi::Funnel::ClassificationClient, classify: result)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end

    expect(conversation.reload.custom_attributes['umi_sales_status']).to eq('not_sales')
    expect(conversation.label_list).to include('recruitment')
    expect(conversation.contact.reload.custom_attributes.slice(*Umi::Funnel::Configuration::ROLES.keys)).to be_empty
    expect(conversation.contact.additional_attributes.dig('umi_klaviyo_sync', 'roles')).to be_nil
    expect(Umi::ConversionDelivery.count).to eq(0)
  end

  it 'does not apply a stale answer when a new incoming message has not reached the event recorder yet' do
    Umi::Funnel::EventRecorder.capture_message(message)
    allow(Umi::Funnel::EventRecorder).to receive(:capture_message).and_wrap_original do |original, candidate|
      original.call(candidate) unless candidate.content == 'Sorry, wrong shop'
    end
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Sorry, wrong shop')
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end

    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified')).to be_empty
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload).to include('outcome' => 'stale')
  end

  context 'with the collaboration segment enabled' do
    let(:bridge) { create(:user, account: account, name: 'UMI', display_name: 'UMI') }
    let(:pitch) do
      create(:message, conversation: conversation, account: account, content: 'Can I make a video in exchange for a gifted dress?',
                       created_at: 40.seconds.ago)
    end
    let(:collaboration_decision) do
      { 'status' => 'not_sales', 'topics' => [{ 'label' => 'collaboration_request', 'evidence_message_ids' => [pitch.id] }],
        'roles' => [], 'reason' => 'Gifted content proposal', 'evidence_message_ids' => [pitch.id],
        'collaboration_offer' => "Offers a video\n in exchange for a gifted dress." }
    end

    before do
      InstallationConfig.create!(name: 'UMI_CUSTOMER_ACKNOWLEDGEMENTS', value: {
                                   'inbox_ids' => [], 'segments' => {
                                     'collaboration_request' => { 'inbox_ids' => [conversation.inbox_id], 'started_at' => 1.hour.ago.utc.iso8601 }
                                   }
                                 })
    end

    it 'applies a pure gifted-content pitch and sends the segment template from the bridge user' do
      client = instance_double(Umi::Funnel::ClassificationClient, classify: collaboration_decision)
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
      with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s do
        Umi::Funnel::ConversationClassifier.new(conversation).perform
      end

      expect(conversation.reload.custom_attributes['umi_sales_status']).to eq('not_sales')
      expect(conversation.custom_attributes['umi_collaboration_offer']).to eq('Offers a video in exchange for a gifted dress.')
      expect(conversation.label_list).to include('collaboration_request')
      expect(conversation.messages.template.sole.sender).to eq(bridge)
      expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload).to include('policy_version' => '8')
    end

    context 'when publishing collaboration label changes' do
      let(:dispatcher) { Rails.configuration.dispatcher }
      let(:label_updates) { [] }
      let(:client) { instance_double(Umi::Funnel::ClassificationClient, classify: collaboration_decision) }

      around do |example|
        with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s,
                          UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
          example.run
        end
      end

      before do
        allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
        allow(dispatcher).to receive(:dispatch).and_wrap_original do |dispatch, event, time, data|
          if event == Conversation::CONVERSATION_UPDATED && data[:conversation] == conversation
            labels = data[:changed_attributes]&.[]('label_list')
            label_updates << labels if labels
          end
          dispatch.call(event, time, data)
        end
      end

      %i[existing new none].each do |role|
        it "dispatches the collaboration label change with role state #{role}" do
          if role == :existing
            conversation.contact.update!(custom_attributes: { 'umi_influencer' => 'yes' })
            conversation.update!(label_list: ['influencer'])
            label_updates.clear
          end
          collaboration_decision['roles'] << { 'role' => 'umi_influencer', 'evidence_message_ids' => [pitch.id] } unless role == :none

          Umi::Funnel::ConversationClassifier.new(conversation).perform

          prior_labels = role == :none ? [] : ['influencer']
          expected_labels = prior_labels + ['collaboration_request']
          expect(conversation.reload.label_list).to match_array(expected_labels)
          expect(conversation.messages.template.sole.sender).to eq(bridge)
          expect(label_updates).to match([[match_array(prior_labels), match_array(expected_labels)]])
        end
      end

      it 'fills a missing offer on re-evaluation without saving the conversation, dispatching labels or replying again' do
        collaboration_decision['collaboration_offer'] = ''
        Umi::Funnel::ConversationClassifier.new(conversation).perform
        expect(conversation.messages.template.sole.sender).to eq(bridge)
        follow_up = create(:message, conversation: conversation, account: account, content: 'I can film next week.', created_at: 35.seconds.ago)
        collaboration_decision['collaboration_offer'] = 'Offers a video in exchange for a gifted dress.'
        allow(conversation).to receive(:save!).and_call_original
        allow(Umi::Funnel::CustomerProjection).to receive(:apply!).and_call_original

        expect { Umi::Funnel::ConversationClassifier.new(conversation).perform }
          .to change { conversation.reload.custom_attributes['umi_collaboration_offer'] }
          .from(nil).to('Offers a video in exchange for a gifted dress.')

        evaluation = Umi::ConversationEvent.where(conversation_id: conversation.id, event_type: 'classification_evaluated').order(:id).last
        expect(evaluation.payload).to include('input_message_id' => follow_up.id, 'outcome' => 'applied')
        expect(conversation.messages.template.count).to eq(1)
        expect(conversation).not_to have_received(:save!)
        expect(Umi::Funnel::CustomerProjection).not_to have_received(:apply!)
        expect(label_updates).to eq([[[], ['collaboration_request']]])
      end
    end

    it 'still classifies a pitch with an unsafe offer without retaining the raw summary' do
      collaboration_decision['collaboration_offer'] = 'Offers a video for THB 1200.'
      client = instance_double(Umi::Funnel::ClassificationClient, classify: collaboration_decision)
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
      with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s do
        Umi::Funnel::ConversationClassifier.new(conversation).perform
      end

      expect(conversation.reload.label_list).to include('collaboration_request')
      expect(conversation.custom_attributes).not_to have_key('umi_collaboration_offer')
      expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload.dig('decision', 'collaboration_offer')).to eq('')
    end

    it 'preserves an existing summary when a later classification suggests a different clean summary' do
      conversation.update!(custom_attributes: { 'umi_collaboration_offer' => 'Offers a styling shoot.' })
      client = instance_double(Umi::Funnel::ClassificationClient, classify: collaboration_decision)
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
      with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s do
        Umi::Funnel::ConversationClassifier.new(conversation).perform
      end

      expect(conversation.reload.custom_attributes['umi_collaboration_offer']).to eq('Offers a styling shoot.')
    end

    it 'does not write an offer when the contact is redacted during inference' do
      client = instance_double(Umi::Funnel::ClassificationClient)
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
      collaboration_decision
      allow(client).to receive(:classify) do
        conversation.contact.update!(additional_attributes: { 'umi_profile_redacted' => true })
        collaboration_decision
      end
      with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
        Umi::Funnel::ConversationClassifier.new(conversation).perform
      end

      expect(client).to have_received(:classify).once
      expect(conversation.reload.custom_attributes).not_to have_key('umi_collaboration_offer')
    end

    it 'keeps a creator who asks for a fitting in the sales flow without sending a template' do
      message.update!(content: 'Can I book a fitting for this dress? I also make outfit videos and would love to collaborate.')
      Umi::Funnel::EventRecorder.capture_message(message)
      decision.fetch('topics') << { 'label' => 'collaboration_request', 'evidence_message_ids' => [message.id] }
      decision['collaboration_offer'] = 'Offers to make an outfit video.'
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(instance_double(Umi::Funnel::ClassificationClient, classify: decision))
      with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s do
        Umi::Funnel::ConversationClassifier.new(conversation).perform
      end

      expect(conversation.reload.custom_attributes['umi_sales_status']).to eq('qualified')
      expect(conversation.label_list).to include('intent-ready-to-order')
      expect(conversation.label_list).not_to include('collaboration_request')
      expect(conversation.custom_attributes).not_to have_key('umi_collaboration_offer')
      expect(conversation.messages.template).to be_empty
    end

    %w[qualified order_placed purchased].each do |status|
      it "keeps a later collaboration pitch out of a preserved #{status} conversation" do
        if status == 'qualified'
          Umi::Funnel::ConversationTransition.new(conversation: conversation, actor: create(:user, account: account), status: status,
                                                  reason: 'Requested a reservation', evidence_message_ids: [message.id]).perform
        else
          conversation.project_umi_sales_status!(status)
        end
        client = instance_double(Umi::Funnel::ClassificationClient, classify: collaboration_decision)
        allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)

        with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s do
          Umi::Funnel::ConversationClassifier.new(conversation).perform
        end

        expect(conversation.reload.custom_attributes['umi_sales_status']).to eq(status)
        expect(conversation.label_list).not_to include('collaboration_request')
        expect(conversation.custom_attributes).not_to have_key('umi_collaboration_offer')
        expect(conversation.messages.template).to be_empty
        expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload).to include('outcome' => 'applied')
      end
    end

    %w[intent-size-advice support-refund].each do |label|
      it "keeps a later collaboration pitch out of a thread already carrying #{label}" do
        conversation.update!(label_list: [label])
        client = instance_double(Umi::Funnel::ClassificationClient, classify: collaboration_decision)
        allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)

        with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_COMMERCE_BRIDGE_USER_ID: bridge.id.to_s do
          Umi::Funnel::ConversationClassifier.new(conversation).perform
        end

        expect(conversation.reload.label_list).to eq([label])
        expect(conversation.custom_attributes).not_to have_key('umi_collaboration_offer')
        expect(conversation.messages.template).to be_empty
        expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload).to include('outcome' => 'applied')
      end
    end
  end

  describe '.summarize_collaboration_offers' do
    let(:client) { instance_double(Umi::Funnel::ClassificationClient) }
    let(:offer_decision) do
      { 'status' => 'not_sales', 'topics' => [{ 'label' => 'collaboration_request', 'evidence_message_ids' => [message.id] }],
        'roles' => [{ 'role' => 'umi_influencer', 'evidence_message_ids' => [message.id] }], 'reason' => 'Creator pitch',
        'evidence_message_ids' => [message.id], 'collaboration_offer' => 'Offers a video for a gifted dress.' }
    end

    before do
      conversation.update!(label_list: %w[collaboration-pending keep-me], custom_attributes: { 'unrelated' => 'keep' })
      message.update!(content: 'Can I make a video in exchange for a gifted dress?')
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
      allow(client).to receive(:classify).and_return(offer_decision)
    end

    it 'previews a screened summary without altering the conversation' do
      summaries = nil
      expect do
        summaries = Umi::Funnel::ConversationClassifier.summarize_collaboration_offers
      end.not_to(change { conversation.reload.attributes })
      expect(summaries).to eq(conversation.id => 'Offers a video for a gifted dress.')
      expect(client).to have_received(:classify).once
    end

    %i[open pending snoozed].each do |status|
      it "fills only the empty marker for a #{status} queue entry" do
        conversation.update!(status: status)
        attrs = conversation.reload.attributes
        expect do
          Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)
        end.to change { conversation.reload.custom_attributes['umi_collaboration_offer'] }.from(nil).to('Offers a video for a gifted dress.')
        expect(conversation.attributes.except('custom_attributes')).to eq(attrs.except('custom_attributes'))
        expect(conversation.custom_attributes['unrelated']).to eq('keep')
        expect(conversation.label_list).to contain_exactly('collaboration-pending', 'keep-me')
        expect(conversation.messages).to contain_exactly(message)
        expect(conversation.contact.reload.custom_attributes).not_to have_key('umi_influencer')
        expect(Umi::ConversationEvent.where(event_type: %w[classification_evaluated classification_changed])).to be_empty
      end
    end

    it 'skips resolved, redacted, mixed, unlabeled and already summarized entries before inference' do
      conversation.update!(status: :resolved)
      Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)
      conversation.update!(status: :open)
      conversation.contact.update!(additional_attributes: { 'umi_profile_redacted' => true })
      Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)
      conversation.contact.update!(additional_attributes: {})
      conversation.update!(label_list: %w[collaboration-pending support-refund])
      Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)
      conversation.update!(label_list: %w[keep-me])
      Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)
      conversation.update!(label_list: %w[collaboration-pending], custom_attributes: { 'umi_collaboration_offer' => 'Existing offer.' })
      Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)

      expect(client).not_to have_received(:classify)
      expect(conversation.reload.custom_attributes['umi_collaboration_offer']).to eq('Existing offer.')
    end

    it 'discards a result when the queue entry changes during inference' do
      allow(client).to receive(:classify) do
        conversation.update!(label_list: %w[keep-me])
        offer_decision
      end

      Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)

      expect(conversation.reload.custom_attributes).not_to have_key('umi_collaboration_offer')
    end

    it 'preserves a marker filled while inference was running' do
      allow(client).to receive(:classify) do
        conversation.update!(custom_attributes: conversation.custom_attributes.merge('umi_collaboration_offer' => 'Offers a styling shoot.'))
        offer_decision
      end

      expect(Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)).to eq({})
      expect(conversation.reload.custom_attributes['umi_collaboration_offer']).to eq('Offers a styling shoot.')
    end

    it 'ignores a new support topic and declines to fill the marker' do
      offer_decision.fetch('topics') << { 'label' => 'support-refund', 'evidence_message_ids' => [message.id] }

      expect(Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)).to eq({})
      expect(conversation.reload.custom_attributes).not_to have_key('umi_collaboration_offer')
      expect(conversation.label_list).to contain_exactly('collaboration-pending', 'keep-me')
    end

    [
      Faraday::TimeoutError.new('private provider data'),
      Faraday::ConnectionFailed.new(Net::OpenTimeout.new('private provider data')),
      RubyLLM::ServiceUnavailableError.new(Faraday::Env.from(status: 504), 'private provider data')
    ].each do |timeout|
      it "reports a #{timeout.class.name} timeout and an invalid decision per entry and still fills a later offer" do
        invalid = create(:conversation, account: account, inbox: conversation.inbox, label_list: ['collaboration-pending'])
        later = create(:conversation, account: account, inbox: conversation.inbox, label_list: ['collaboration-pending'])
        invalid_message = create(:message, :incoming, conversation: invalid, account: account, content: 'Interested in a collaboration.')
        later_message = create(:message, :incoming, conversation: later, account: account, content: 'I can make a video for a gifted dress.')

        allow(client).to receive(:classify).with(hash_including(input_message_id: message.id)).and_raise(timeout)
        allow(client).to receive(:classify).with(hash_including(input_message_id: invalid_message.id)).and_return('private invalid response')
        allow(client).to receive(:classify).with(hash_including(input_message_id: later_message.id)).and_return(
          offer_decision.merge('topics' => [{ 'label' => 'collaboration_request', 'evidence_message_ids' => [later_message.id] }],
                               'roles' => [], 'evidence_message_ids' => [later_message.id])
        )

        results = Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true)

        expect(results).to eq(conversation.id => { error: timeout.class.name },
                              invalid.id => { error: 'Umi::Funnel::ClassificationClient::InvalidDecision' },
                              later.id => 'Offers a video for a gifted dress.')
        expect(conversation.reload.custom_attributes).not_to have_key('umi_collaboration_offer')
        expect(invalid.reload.custom_attributes).not_to have_key('umi_collaboration_offer')
        expect(later.reload.custom_attributes['umi_collaboration_offer']).to eq('Offers a video for a gifted dress.')
      end
    end

    it 'lets a provider authentication error surface' do
      allow(client).to receive(:classify).and_raise(RubyLLM::UnauthorizedError, 'Invalid API key')

      expect { Umi::Funnel::ConversationClassifier.summarize_collaboration_offers(write: true) }.to raise_error(RubyLLM::UnauthorizedError)
    end
  end

  it 'clears the existing offer marker when the contact is erased' do
    conversation.update!(custom_attributes: { 'umi_collaboration_offer' => 'Offers a shoot.', 'unrelated' => 'keep' })
    Umi::Shopify::CustomerRedactionService.new(conversation.contact).perform

    expect(conversation.reload.custom_attributes).to eq('unrelated' => 'keep')
    expect(conversation.contact.reload.additional_attributes['umi_profile_redacted']).to be(true)
  end

  it 'rejects evidence made private while inference was running' do
    Umi::Funnel::EventRecorder.capture_message(message)
    other = create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Thank you', created_at: 45.seconds.ago)
    decision['evidence_message_ids'] << other.id
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      message.update!(private: true)
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end

    expect(conversation.reload.label_list).not_to include('intent-ready-to-order')
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified')).to be_empty
  end

  it 'rejects evidence soft-deleted while inference was running' do
    Umi::Funnel::EventRecorder.capture_message(message)
    other = create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Thank you', created_at: 45.seconds.ago)
    decision['evidence_message_ids'] << other.id
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      message.update!(content: 'This message was deleted', deleted: true)
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end

    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(conversation.label_list).not_to include('intent-ready-to-order')
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified')).to be_empty
  end

  it 'keeps a human correction made during inference and records the losing result' do
    Umi::Funnel::EventRecorder.capture_message(message)
    actor = create(:user, account: account)
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      Umi::Funnel::ConversationTransition.new(conversation: conversation, status: 'not_sales', actor: actor,
                                              reason: 'This is a collaboration request', evidence_message_ids: [message.id]).perform
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end

    expect(conversation.reload.custom_attributes['umi_sales_status']).to eq('not_sales')
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified')).to be_empty
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('manual_override')
  end

  it 'does not reuse rejected buying evidence after a later greeting' do
    Umi::Funnel::EventRecorder.capture_message(message)
    actor = create(:user, account: account)
    Umi::Funnel::ConversationTransition.new(conversation: conversation, status: 'not_sales', actor: actor,
                                            reason: 'This is not a purchase request', evidence_message_ids: [message.id]).perform
    greeting = create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Hi again',
                                created_at: 40.seconds.ago)
    decision['evidence_message_ids'] << greeting.id
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end

    expect(conversation.reload.custom_attributes['umi_sales_status']).to eq('not_sales')
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified')).to be_empty
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('failed')
  end

  it 'does not replay a shadow result when automatic mode starts' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    Umi::Funnel::ConversationClassifier.new(conversation).perform
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.enqueue
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end

    expect(client).to have_received(:classify).once
    expect(Umi::ConversionDelivery.count).to eq(0)
    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
  end

  it 'does not turn pre-activation buying evidence into a conversion after a new greeting' do
    Umi::Funnel::EventRecorder.capture_message(message)
    greeting = create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Hi again',
                                created_at: 40.seconds.ago)
    decision['evidence_message_ids'] << greeting.id
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_FUNNEL_CLASSIFIER_AUTO_STARTED_AT: 50.seconds.ago.utc.iso8601 do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(Umi::ConversionDelivery.count).to eq(0)
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('failed')
  end

  %w[qualified order_placed purchased].each do |status|
    it "preserves #{status} when a later message asks for a refund" do
      Umi::Funnel::EventRecorder.capture_message(message)
      if status == 'qualified'
        Umi::Funnel::ConversationTransition.new(conversation: conversation, actor: create(:user, account: account), status: status,
                                                reason: 'Requested a reservation', evidence_message_ids: [message.id]).perform
      else
        conversation.project_umi_sales_status!(status)
      end
      refund = create(:message, conversation: conversation, account: account, message_type: :incoming,
                                content: 'How can I return it for a refund?', created_at: 40.seconds.ago)
      Umi::Funnel::EventRecorder.capture_message(refund)
      previous_events = Umi::ConversationEvent.where(event_type: %w[classification_changed conversation_qualified]).pluck(:id)
      previous_deliveries = Umi::ConversionDelivery.pluck(:id)
      decision.merge!('status' => 'not_sales', 'topics' => [{ 'label' => 'support-refund', 'evidence_message_ids' => [refund.id] }],
                      'reason' => 'Refund assistance', 'evidence_message_ids' => [refund.id])
      client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
      with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
        Umi::Funnel::ConversationClassifier.new(conversation).perform
      end
      expect(conversation.reload.custom_attributes['umi_sales_status']).to eq(status)
      expect(conversation.label_list).to include('support-refund')
      expect(Umi::ConversationEvent.where(event_type: %w[classification_changed conversation_qualified]).pluck(:id)).to eq(previous_events)
      expect(Umi::ConversionDelivery.pluck(:id)).to eq(previous_deliveries)
    end
  end

  it 'records uncertainty without projecting topics or status' do
    Umi::Funnel::EventRecorder.capture_message(message)
    decision.merge!('status' => 'uncertain', 'evidence_message_ids' => [])
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(conversation.label_list).to be_empty
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('uncertain')
  end

  it 'records one sanitized failure and does not repeatedly infer the same input' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify).and_raise(Timeout::Error, 'secret provider body')
    2.times { Umi::Funnel::ConversationClassifier.new(conversation).perform }
    expect(client).to have_received(:classify).once
    payload = Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload
    expect(payload).to include('outcome' => 'failed', 'error' => 'Timeout::Error')
    expect(payload.to_json).not_to include('secret provider body')
  end

  it 'does not write a result or qualification after contact erasure during inference' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      Umi::Shopify::CustomerRedactionService.new(conversation.contact).perform
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated')).to be_empty
    expect(Umi::ConversionDelivery.count).to eq(0)
  end

  %w[off disabled_account other_inbox].each do |condition|
    it "does not infer or write for #{condition}" do
      Umi::Funnel::EventRecorder.capture_message(message)
      overrides = { 'off' => { UMI_FUNNEL_CLASSIFIER_MODE: 'off' }, 'disabled_account' => { UMI_FUNNEL_ACCOUNT_IDS: '' },
                    'other_inbox' => { UMI_FUNNEL_CLASSIFIER_INBOX_IDS: (conversation.inbox_id + 1).to_s } }.fetch(condition)
      expect(Umi::Funnel::ClassificationClient).not_to receive(:new)
      with_modified_env(**overrides) { Umi::Funnel::ConversationClassifier.new(conversation).perform }
      expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated')).to be_empty
    end
  end

  it 'does not apply either of two overlapping responses twice' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      allow(client).to receive(:classify).and_return(decision)
      Umi::Funnel::ConversationClassifier.new(Conversation.find(conversation.id)).perform
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').count).to eq(1)
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified').count).to eq(1)
    expect(Umi::ConversionDelivery.count).to eq(2)
  end

  it 'schedules only new evidence and exposes outcomes in the existing report' do
    Umi::Funnel::EventRecorder.capture_message(message)
    expect { Umi::Funnel::ConversationClassifier.enqueue }.to have_enqueued_job(Umi::Funnel::ClassificationJob).with(conversation.id)
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    Umi::Funnel::ClassificationJob.perform_now(conversation.id)
    expect { Umi::Funnel::ConversationClassifier.enqueue }.not_to have_enqueued_job(Umi::Funnel::ClassificationJob)
    expect(Umi::Funnel::Report.perform(account_id: account.id, since: 1.day.ago)[:classifier_outcomes]).to eq('shadow' => 1)
  end

  it 'ignores private, outgoing and recovered messages as classification triggers' do
    message.update!(private: true)
    Umi::ConversationEvent.where(conversation_id: conversation.id).delete_all
    create(:message, conversation: conversation, account: account, message_type: :outgoing, content: 'Let me know')
    create(:message, conversation: conversation, account: account, message_type: :incoming,
                     content: 'Imported buying request', content_attributes: { umi_recovered: true })
    expect(Umi::Funnel::ClassificationClient).not_to receive(:new)
    Umi::Funnel::ConversationClassifier.new(conversation).perform
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated')).to be_empty
  end

  it 'leaves statuses unchanged when mode is disabled during inference' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      allow(Umi::Funnel::ConversationClassifier).to receive(:mode).and_return('off')
      decision
    end
    Umi::Funnel::ConversationClassifier.new(conversation).perform
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated')).to be_empty
    expect(Umi::ConversionDelivery.count).to eq(0)
  end

  %w[deleted private recovered soft_deleted].each do |change|
    it "does not schedule an observed message that is now #{change}" do
      Umi::Funnel::EventRecorder.capture_message(message)
      case change
      when 'deleted' then message.delete
      when 'private' then message.update!(private: true)
      when 'soft_deleted' then message.update!(content: 'This message was deleted', deleted: true)
      when 'recovered'
        message.update!(content_attributes: { 'umi_recovered' => true })
        expect(message.reload.content_attributes['umi_recovered']).to be(true)
      end
      expect(Umi::Funnel::ClassificationClient).not_to receive(:new)
      expect { Umi::Funnel::ConversationClassifier.enqueue }.not_to have_enqueued_job(Umi::Funnel::ClassificationJob)
      expect { Umi::Funnel::ConversationClassifier.new(conversation).perform }.not_to raise_error
    end
  end

  it 'preserves qualification history when a later inactive conversation asks for support' do
    actor = create(:user, account: account)
    Umi::Funnel::ConversationTransition.new(conversation: conversation, status: 'qualified', actor: actor,
                                            reason: 'Requested a fitting', evidence_message_ids: [message.id]).perform
    Umi::Funnel::ConversationTransition.new(conversation: conversation, status: 'inactive', actor: actor,
                                            reason: 'No further answer', evidence_message_ids: []).perform
    newer = create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Where is my other order?',
                             created_at: 40.seconds.ago)
    decision.merge!('status' => 'not_sales', 'topics' => [{ 'label' => 'support-order-tracking', 'evidence_message_ids' => [newer.id] }],
                    'evidence_message_ids' => [newer.id])
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(conversation.reload.custom_attributes['umi_sales_status']).to eq('inactive')
    expect(conversation.label_list).to include('support-order-tracking')
    expect(Umi::ConversationEvent.where(event_type: 'classification_changed').order(:id).last.payload['status']).to eq('inactive')
  end

  it 'preserves complete long history and attachment metadata without truncation' do
    message.update!(content: 'Earlier context. ' * 2500)
    newer = create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Do not reserve it anymore',
                             created_at: 40.seconds.ago)
    newer.attachments.create!(account: account, file_type: :image, external_url: 'https://example.test/photo.jpg')
    decision.merge!('status' => 'engaged', 'evidence_message_ids' => [newer.id])
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    queries = []
    subscriber = lambda do |*args|
      sql = args.last[:sql]
      queries << sql if sql.match?(/SELECT.+FROM "attachments"/i)
    end
    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(queries.size).to be <= 2
    expect(client).to have_received(:classify) do |input|
      expect(input[:messages].last).to include(id: newer.id, text: newer.content, attachments: true)
      expect(input[:messages].first[:attachments]).to be(false)
      expect(input[:messages].first[:text]).to eq(message.content)
      expect(input[:truncated]).to be(false)
    end
  end

  it 'holds malformed decisions without storing raw provider text' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient, classify: 'secret invalid response')
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    Umi::Funnel::ConversationClassifier.new(conversation).perform
    payload = Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload
    expect(payload).to include('outcome' => 'failed', 'decision' => {})
    expect(payload.to_json).not_to include('secret invalid response')
  end

  it 'rejects evidence from another conversation' do
    Umi::Funnel::EventRecorder.capture_message(message)
    other = create(:message, account: account)
    decision['evidence_message_ids'] = [other.id]
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(Umi::ConversionDelivery.count).to eq(0)
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('failed')
  end

  it 'includes pre-collection customer history and staff replies saved after the incoming trigger' do
    message
    earlier = create(:message, conversation: conversation, account: account, message_type: :incoming,
                               content: 'My previous purchase fitted well', created_at: 3.days.ago)
    reply = create(:message, conversation: conversation, account: account, message_type: :outgoing,
                             content: 'We can reserve the medium', created_at: 35.seconds.ago)
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    Umi::Funnel::ConversationClassifier.new(conversation).perform
    expect(client).to have_received(:classify) do |input|
      expect(input[:messages].map { |row| row[:id] }).to include(earlier.id, reply.id)
    end
  end

  it 'does not apply an answer after the conversation is resolved during inference' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      conversation.resolved!
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified')).to be_empty
  end

  it 'rejects a result when included old public text changes during inference' do
    Umi::Funnel::EventRecorder.capture_message(message)
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      message.update!(content: 'Actually I am contacting you about a collaboration')
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('stale')
  end

  it 'makes no provider call for an over-budget whole context and deduplicates the diagnostic note' do
    message
    expect(Umi::Funnel::ClassificationClient).not_to receive(:new)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_FUNNEL_CLASSIFIER_INPUT_MAX_BYTES: '100' do
      with_modified_env UMI_FUNNEL_CLASSIFIER_ACCEPTED_CONFIGURATION: Umi::Funnel::ClassificationClient.configuration_digest do
        2.times do |index|
          create(:message, conversation: conversation, account: account, message_type: :incoming, content: "Hello #{index}",
                           created_at: 40.seconds.ago)
          Umi::Funnel::ConversationClassifier.new(conversation).perform
        end
      end
    end
    outcomes = Umi::ConversationEvent.where(event_type: 'classification_evaluated').map(&:payload)
    expect(outcomes.size).to eq(2)
    expect(outcomes).to all(include('outcome' => 'uncertain', 'reason_code' => 'context_too_large'))
    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(conversation.messages.where(private: true).count).to eq(1)
  end

  it 'keeps shadow attachment-only uncertainty out of the timeline and provider' do
    message.update!(content: nil)
    message.attachments.create!(account: account, file_type: :image, external_url: 'https://example.test/photo.jpg')
    expect(Umi::Funnel::ClassificationClient).not_to receive(:new)
    Umi::Funnel::ConversationClassifier.new(conversation).perform
    payload = Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload
    expect(payload).to include('reason_code' => 'attachment_context_required')
    expect(conversation.messages.where(private: true)).to be_empty
  end

  it 'applies status topics and an unknown positive relationship in one marked note without fan-out duplicates' do
    message
    decision['status'] = 'not_sales'
    decision['roles'] = [{ 'role' => 'umi_influencer', 'evidence_message_ids' => [message.id] }]
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
      Umi::Funnel::CustomerProjectionJob.perform_now(conversation.contact_id)
    end
    expect(conversation.reload.label_list).to include('influencer', 'intent-ready-to-order')
    expect(conversation.contact.reload.custom_attributes['umi_influencer']).to eq('yes')
    note = conversation.messages.where(private: true).sole
    expect(note.content).to include('Sales status:', 'Topics added:', 'influencer: unknown → yes')
    expect(note.content_attributes.dig(Umi::Funnel::CustomerProjection::NOTE_MARKER, 'kind')).to eq('classification_applied')
    expect(note.sender).to be_nil
  end

  it 'rolls back all local changes and qualification when the combined note cannot be stored' do
    message
    decision['roles'] = [{ 'role' => 'umi_wholesale', 'evidence_message_ids' => [message.id] }]
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(Umi::Funnel::CustomerProjection).to receive(:write_note!).and_raise(ActiveRecord::RecordInvalid)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(conversation.label_list).to be_empty
    expect(conversation.contact.reload.custom_attributes['umi_wholesale']).to be_nil
    expect(conversation.contact.additional_attributes.dig('umi_klaviyo_sync', 'roles')).to be_nil
    expect(Umi::ConversationEvent.where(event_type: 'conversation_qualified')).to be_empty
    expect(Umi::ConversionDelivery.count).to eq(0)
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('failed')
  end

  it 'does not reactivate a topic removed by an operator using older buying evidence' do
    message
    actor = create(:user, account: account)
    with_modified_env UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
      conversation.update_labels(['intent-ready-to-order'])
      allow(Current).to receive(:user).and_return(actor)
      conversation.update_labels([])
    end
    greeting = create(:message, conversation: conversation, account: account, message_type: :incoming,
                                content: 'Hello again', created_at: 40.seconds.ago)
    decision.merge!('status' => 'engaged', 'evidence_message_ids' => [greeting.id])
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(conversation.reload.label_list).not_to include('intent-ready-to-order')
    expect(conversation.custom_attributes['umi_sales_status']).to eq('engaged')
  end

  it 'allows a genuinely new topic request after the operator removal' do
    freeze_time do
      message
      actor = create(:user, account: account)
      with_modified_env UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
        conversation.update_labels(['intent-ready-to-order'])
        allow(Current).to receive(:user).and_return(actor)
        conversation.update_labels([])
      end
      travel 1.minute
      fresh = create(:message, conversation: conversation, account: account, message_type: :incoming, content: 'Please reserve a blue dress')
      travel 1.minute
      decision['evidence_message_ids'] = [fresh.id]
      decision['topics'].first['evidence_message_ids'] = [fresh.id]
      client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
      with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
        Umi::Funnel::ConversationClassifier.new(conversation).perform
      end
      expect(conversation.reload.label_list).to include('intent-ready-to-order')
    end
  end

  it 'keeps topic corrections committed while inference is running' do
    message
    conversation.update!(label_list: ['support-refund'])
    actor = create(:user, account: account)
    client = instance_double(Umi::Funnel::ClassificationClient)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    allow(client).to receive(:classify) do
      allow(Current).to receive(:user).and_return(actor)
      conversation.update_labels([])
      decision
    end
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_CUSTOMER_CONTEXT_ACCOUNT_IDS: account.id.to_s do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('manual_override')
  end

  it 'holds a changed configuration until its exact tuple has a fresh quality acceptance' do
    message
    client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
    allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
    with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto', UMI_FUNNEL_CLASSIFIER_INPUT_MAX_BYTES: '500001' do
      Umi::Funnel::ConversationClassifier.new(conversation).perform
    end
    expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
    expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('configuration_unaccepted')
  end

  %w[umi_vip umi_high_value recruitment].each do |role|
    it "rejects forbidden AI #{role} proposals without local mutation" do
      message
      decision['roles'] = [{ 'role' => role, 'evidence_message_ids' => [message.id] }]
      client = instance_double(Umi::Funnel::ClassificationClient, classify: decision)
      allow(Umi::Funnel::ClassificationClient).to receive(:new).and_return(client)
      with_modified_env UMI_FUNNEL_CLASSIFIER_MODE: 'auto' do
        Umi::Funnel::ConversationClassifier.new(conversation).perform
      end
      expect(conversation.reload.custom_attributes['umi_sales_status']).to be_nil
      expect(Umi::ConversationEvent.where(event_type: 'classification_evaluated').sole.payload['outcome']).to eq('failed')
    end
  end
end
