# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Shumabit::AskSendDelivery do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account, channel: build(:channel_line, account: account)) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:message) { create(:message, message_type: :outgoing, account: account, inbox: inbox, conversation: conversation, content: 'Hello there.') }
  let(:recipient) { conversation.contact_inbox.source_id }
  let!(:row) do
    Umi::AskSend.create!(account_id: account.id, go_ref: 'ask:Proof', state: 'pending', operation_key: 'reply:7',
                         message_id: message.id, fingerprint: 'example', content_sha256: Digest::SHA256.hexdigest(message.content),
                         recipient: recipient, conversation_id: conversation.id, contact_id: conversation.contact_id, inbox_id: inbox.id,
                         channel_type: inbox.channel_type)
  end

  it 'passes checked values to LINE once and records the delivery proof', :aggregate_failures do
    client = instance_double(Line::Bot::Client)
    allow(Line::Bot::Client).to receive(:new).and_return(client)
    reply = instance_double(Net::HTTPOK, body: '{}', code: '200')
    allow(client).to receive(:push_message).with(recipient, { type: 'text', text: message.content }).and_return(reply)

    2.times { Line::SendOnLineService.new(message: message).perform }
    expect(client).to have_received(:push_message).once
    expect(row.reload).to have_attributes(state: 'sent', proof: { 'type' => 'line_delivered' })
  end

  it 'fails closed for drift in the persisted body without calling LINE', :aggregate_failures do
    message.update!(content: 'Something else.')
    expect_any_instance_of(Channel::Line).not_to receive(:client) # rubocop:disable RSpec/AnyInstance

    Line::SendOnLineService.new(message: message).perform
    expect(row.reload).to have_attributes(state: 'failed', reason: 'body_changed')
    expect(message.reload).to have_attributes(status: 'failed', external_error: 'body_changed')
  end

  it 'fails closed if the LINE recipient changes before delivery' do
    row
    conversation.contact_inbox.update!(source_id: 'new-address')
    expect(Line::Bot::Client).not_to receive(:new)

    SendReplyJob.perform_now(message.id)
    expect(row.reload).to have_attributes(state: 'failed', reason: 'destination_changed', operation_key: nil)
  end

  it 'keeps an ambiguous provider attempt reserved when the native job retries', :aggregate_failures do
    client = instance_double(Line::Bot::Client)
    allow(Line::Bot::Client).to receive(:new).and_return(client)
    allow(client).to receive(:push_message).and_raise(Net::ReadTimeout)

    2.times { SendReplyJob.perform_now(message.id) }

    expect(client).to have_received(:push_message).once
    expect(row.reload).to have_attributes(state: 'failed', reason: 'delivery_unconfirmed', operation_key: 'reply:7')
    expect(message.reload).to have_attributes(status: 'failed', external_error: 'delivery_unconfirmed')
  end

  it 'records a LINE 500 as unconfirmed and keeps the operation reserved', :aggregate_failures do
    client = instance_double(Line::Bot::Client)
    allow(Line::Bot::Client).to receive(:new).and_return(client)
    reply = instance_double(Net::HTTPInternalServerError, code: '500')
    allow(client).to receive(:push_message).with(recipient, { type: 'text', text: message.content }).and_return(reply)

    2.times { SendReplyJob.perform_now(message.id) }

    expect(client).to have_received(:push_message).once
    expect(message.reload).to have_attributes(status: 'failed', external_error: 'delivery_unconfirmed')
    expect(row.reload).to have_attributes(state: 'failed', reason: 'delivery_unconfirmed', operation_key: 'reply:7')
  end

  it 'reads a provider failure that commits before the result acquires the ledger lock' do
    row.update!(state: 'claimed')
    allow(row).to receive(:with_lock).and_wrap_original do |lock, &block|
      Messages::StatusUpdateService.new(Message.find(message.id), 'failed', '30003 - Unreachable destination').perform
      lock.call(&block)
    end

    described_class.new(row, message).record_result!({ type: 'source_id', source_id: 'SMapproved' }, rejection: nil)

    expect(row.reload).to have_attributes(state: 'failed', reason: 'provider_rejected', operation_key: nil)
  end

  it 'locks the claimed row when handling a provider failure while the send result is committing' do
    row.update!(state: 'claimed')
    allow(Umi::AskSend).to receive(:find_by).and_wrap_original do |find, **conditions|
      found = find.call(**conditions)
      if found
        allow(found).to receive(:with_lock).and_wrap_original do |lock, &block|
          row.update!(state: 'sent', sent_at: Time.current)
          lock.call(&block)
        end
      end
      found
    end

    Messages::StatusUpdateService.new(message, 'failed', '30003 - Unreachable destination').perform

    expect(row.reload).to have_attributes(state: 'failed', reason: 'provider_rejected', operation_key: nil)
  end

  it 'releases a previously sent operation after a definite late failure' do
    row.update!(state: 'sent', sent_at: Time.current)

    Messages::StatusUpdateService.new(message, 'failed', '30003 - Unreachable destination').perform

    expect(row.reload).to have_attributes(state: 'failed', reason: 'provider_rejected', operation_key: nil)
  end

  it 'fails without using a new widget transport if the conversation moves after approval' do
    conversation.update!(inbox: create(:inbox, account: account))
    expect(Messages::SendEmailNotificationService).not_to receive(:new)
    expect(Line::Bot::Client).not_to receive(:new)

    SendReplyJob.perform_now(message.id)

    expect(row.reload).to have_attributes(state: 'failed', reason: 'target_changed')
  end

  it 'records a definite failure if the approved message disappears before the claim' do
    message.destroy!
    expect(Line::Bot::Client).not_to receive(:new)

    SendReplyJob.perform_now(row.message_id)

    expect(row.reload).to have_attributes(state: 'failed', reason: 'message_missing', operation_key: nil)
  end

  it 'uses the approved address and subject with a plain body and excludes mutable mail headers', :aggregate_failures do
    email_inbox = create(:inbox, :with_email, account: account)
    mail_thread = create(:conversation, account: account, inbox: email_inbox)
    email = create(:message, account: account, inbox: email_inbox, conversation: mail_thread, message_type: :outgoing, content: 'Hello & goodbye.')
    row.update!(message_id: email.id, recipient: 'approved@example.com', subject: 'Re: Approved subject')
    create(:message, account: account, inbox: email_inbox, conversation: mail_thread, message_type: :outgoing,
                     content_attributes: { to_emails: ['other@example.com'], cc_emails: ['copy@example.com'], bcc_emails: ['blind@example.com'] })

    mail = ConversationReplyMailer.with(account: account).email_reply(email).message
    expect(mail.to).to eq(['approved@example.com'])
    expect(mail.cc).to be_blank
    expect(mail.bcc).to be_blank
    expect(mail.subject).to eq('Re: Approved subject')
    expect(mail.mime_type).to eq('text/plain')
    expect(mail.body.decoded).to eq(email.content)
  end

  context 'when sending email' do
    let(:inbox) { create(:inbox, :with_email, account: account) }
    let(:recipient) { conversation.contact.email }
    let(:smtp) { Mail::SMTP.new({}) }

    before do
      row.update!(subject: 'Approved subject')
      allow(ConversationReplyMailer).to receive(:delivery_method).and_return(:smtp)
      transport = smtp
      allow(Mail::SMTP).to receive(:new).and_return(transport)
    end

    it 'records proof only after SMTP returns and makes one call over two attempts', :aggregate_failures do
      allow(smtp).to receive(:deliver!) do |mail|
        expect(row.reload.state).to eq('claimed')
        expect(mail.to).to eq([recipient])
        expect(mail.subject).to eq(row.subject)
        expect(mail.body.decoded).to eq(message.content)
      end
      2.times { SendReplyJob.perform_now(message.id) }

      expect(smtp).to have_received(:deliver!).once
      expect(row.reload).to have_attributes(state: 'sent', proof: { 'type' => 'smtp_returned' })
    end

    it 'sends multiline Cyrillic with the approved line breaks', :aggregate_failures do
      body = "Здравствуйте!\n\nСпасибо за заказ — ждём вас снова."
      message.update!(content: body)
      row.update!(content_sha256: Digest::SHA256.hexdigest(body))
      allow(smtp).to receive(:deliver!) do |mail|
        expect(Mail::Utilities.to_lf(mail.body.decoded)).to eq(body)
      end

      SendReplyJob.perform_now(message.id)

      expect(smtp).to have_received(:deliver!).once
      expect(row.reload).to have_attributes(state: 'sent', proof: { 'type' => 'smtp_returned' })
    end

    {
      Net::SMTPFatalError.new('550 Mailbox unavailable') => ['provider_rejected', nil],
      Net::SMTPServerBusy.new('451 Try again later') => %w[delivery_unconfirmed reply:7]
    }.each do |error, (reason, operation_key)|
      it "classifies #{error.class} without retrying SMTP", :aggregate_failures do
        allow(smtp).to receive(:deliver!).and_raise(error)

        2.times { SendReplyJob.perform_now(message.id) }

        expect(smtp).to have_received(:deliver!).once
        expect(message.reload).to have_attributes(status: 'failed', external_error: reason)
        expect(row.reload).to have_attributes(state: 'failed', reason: reason, operation_key: operation_key)
      end
    end
  end

  context 'when sending through Messenger' do
    let(:inbox) do
      stub_request(:post, %r{graph.facebook.com/[^/]+/me/subscribed_apps})
      channel = create(:channel_facebook_page, account: account, inbox: nil)
      create(:inbox, account: account, channel: channel)
    end

    before do
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, sender: conversation.contact)
    end

    it 'releases a definite rejection and records the expired authorization', :aggregate_failures do
      error = Facebook::Messenger::Bot::AccessTokenError.new('code' => 190, 'message' => 'Error validating access token')
      allow(Facebook::Messenger::Bot).to receive(:deliver).and_raise(error)

      2.times { SendReplyJob.perform_now(message.id) }

      expect(Facebook::Messenger::Bot).to have_received(:deliver).once
      expect(inbox.channel.authorization_error_count).to eq(1)
      expect(message.reload).to have_attributes(status: 'failed', external_error: 'provider_rejected')
      expect(row.reload).to have_attributes(state: 'failed', reason: 'provider_rejected', operation_key: nil)
    end

    {
      1 => Facebook::Messenger::FacebookError, 2 => Facebook::Messenger::FacebookError, 1200 => Facebook::Messenger::Bot::InternalError
    }.each do |code, error_class|
      it "keeps a Messenger error with transient code #{code} reserved", :aggregate_failures do
        allow(Facebook::Messenger::Bot).to receive(:deliver).and_raise(error_class.new('code' => code, 'message' => 'Internal error'))

        2.times { SendReplyJob.perform_now(message.id) }

        expect(Facebook::Messenger::Bot).to have_received(:deliver).once
        expect(message.reload).to have_attributes(status: 'failed', external_error: 'delivery_unconfirmed')
        expect(row.reload).to have_attributes(state: 'failed', reason: 'delivery_unconfirmed', operation_key: 'reply:7')
      end
    end
  end

  context 'when sending through WhatsApp Cloud' do
    let(:inbox) do
      create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false).inbox
    end
    let(:request_url) { %r{https://graph.facebook.com/[^/]+/#{inbox.channel.provider_config.fetch('phone_number_id')}/messages} }

    before do
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, sender: conversation.contact)
    end

    it 'uses the approved session payload once and stores the provider id' do
      request = stub_request(:post, request_url)
                .with { |http| JSON.parse(http.body).values_at('to', 'type', 'text') == [recipient, 'text', { 'body' => message.content }] }
                .to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: { messages: [{ id: 'wamid.approved' }] }.to_json)

      2.times { SendReplyJob.perform_now(message.id) }
      expect(request).to have_been_requested.once
      expect(row.reload.proof).to eq('type' => 'source_id', 'source_id' => 'wamid.approved')
    end

    it 'releases the operation on a structured rejection from the provider' do
      request = stub_request(:post, request_url)
                .to_return(status: 400, headers: { 'Content-Type' => 'application/json' }, body: { error: { code: 131_026 } }.to_json)

      2.times { SendReplyJob.perform_now(message.id) }
      expect(request).to have_been_requested.once
      expect(row.reload).to have_attributes(state: 'failed', reason: 'provider_rejected', operation_key: nil)
    end

    it 'records a WhatsApp 500 as unconfirmed and keeps the operation reserved', :aggregate_failures do
      request = stub_request(:post, request_url)
                .to_return(status: 500, headers: { 'Content-Type' => 'application/json' }, body: { error: { code: 2 } }.to_json)

      2.times { SendReplyJob.perform_now(message.id) }

      expect(request).to have_been_requested.once
      expect(message.reload).to have_attributes(status: 'failed', external_error: 'delivery_unconfirmed')
      expect(row.reload).to have_attributes(state: 'failed', reason: 'delivery_unconfirmed', operation_key: 'reply:7')
    end

    %w[~x~ ~~x~~].each do |text|
      it "refuses WhatsApp client strikethrough in #{text}" do
        policy = Umi::Shumabit::AskSendPolicy
        expect(policy.exact_body?(text, inbox, policy.outbound_body(text, inbox))).to be(false)
      end
    end
  end
end
