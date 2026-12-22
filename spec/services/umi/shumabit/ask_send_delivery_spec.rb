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

  it 'fails closed for drift in the persisted body without calling LINE' do
    message.update!(content: 'Something else.')
    expect_any_instance_of(Channel::Line).not_to receive(:client) # rubocop:disable RSpec/AnyInstance

    Line::SendOnLineService.new(message: message).perform
    expect(row.reload).to have_attributes(state: 'failed', reason: 'body_changed')
  end

  it 'fails closed if the LINE recipient changes before delivery' do
    row
    conversation.contact_inbox.update!(source_id: 'new-address')
    expect(Line::Bot::Client).not_to receive(:new)

    SendReplyJob.perform_now(message.id)
    expect(row.reload).to have_attributes(state: 'failed', reason: 'destination_changed', operation_key: nil)
  end

  it 'keeps an ambiguous provider attempt reserved when the native job retries' do
    client = instance_double(Line::Bot::Client)
    allow(Line::Bot::Client).to receive(:new).and_return(client)
    allow(client).to receive(:push_message).and_raise(Net::ReadTimeout)

    2.times { SendReplyJob.perform_now(message.id) }

    expect(client).to have_received(:push_message).once
    expect(row.reload).to have_attributes(state: 'failed', reason: 'delivery_unconfirmed', operation_key: 'reply:7')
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

    before do
      row.update!(subject: 'Approved subject')
      allow(ConversationReplyMailer).to receive(:delivery_method).and_return(:smtp)
    end

    it 'records proof only after SMTP returns and makes one call over two attempts', :aggregate_failures do
      smtp = Mail::SMTP.new({})
      allow(Mail::SMTP).to receive(:new).and_return(smtp)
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
  end
end
