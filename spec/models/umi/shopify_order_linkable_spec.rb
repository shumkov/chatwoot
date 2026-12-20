# frozen_string_literal: true

require 'rails_helper'

# The behavior is installed through a rebase-safe concern rather than a public
# Message method, so the spec path intentionally describes the feature seam.
# rubocop:disable RSpec/SpecFilePathFormat, RSpec/DescribeMethod
RSpec.describe Message, 'with Shopify order-link rewriting' do
  before do
    allow(SendReplyJob).to receive(:perform_later)
    # Message's search callback is unrelated to this callback-chain contract.
    # rubocop:disable RSpec/AnyInstance
    allow_any_instance_of(described_class).to receive(:reindex_for_search).and_return(true)
    # rubocop:enable RSpec/AnyInstance
  end

  it 'adds a signed conversation token to outbound umi.store links before commit' do
    enqueued_content = nil
    allow(SendReplyJob).to receive(:perform_later) do |message_id|
      enqueued_content = described_class.find(message_id).content
    end
    message = build(
      :message,
      message_type: :outgoing,
      content: 'Your order is here: https://umi.store/products/test-handle'
    )

    message.save!

    expect(enqueued_content).to match(%r{https://umi\.store/products/test-handle\?umi_cw=[^\s]+})
  end

  [
    [:channel_facebook_page, 'instagram_direct_message', 1_000],
    [:channel_instagram, nil, 1_000],
    [:channel_facebook_page, nil, 2_000],
    [:channel_whatsapp, nil, 4_096, { provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false }],
    [:channel_twilio_sms, nil, 1_600],
    [:channel_line, nil, 5_000],
    [:channel_widget, nil, 150_000]
  ].each do |factory, type, limit, options|
    context "with a limit of #{limit} UTF-16 code units on #{factory}" do
      let(:service) { Umi::Shopify::OrderLinkTokenService }
      let(:channel) { create(factory, **options.to_h) }
      let(:content) do
        # The emoji takes two UTF-16 code units. Each Thai padding character takes one.
        url = 'https://umi.store/pages/stores'
        padding = limit - 2 - 1 - url.length - '?umi_cw='.length - 47
        "😀#{'ก' * padding} #{url}"
      end
      let(:message) { build(:message, account: channel.account, inbox: channel.inbox, message_type: :outgoing, content: content) }

      before do
        allow(Facebook::Messenger::Subscriptions).to receive(:subscribe).and_return(true)
        message.conversation.additional_attributes = { 'type' => type } if type
        allow(service).to receive(:discard).and_call_original
      end

      it 'rewrites an emoji reply that fits exactly' do
        message.save!

        expect(message.reload.content).to start_with("#{content}?umi_cw=2.")
        expect(message.content.encode('UTF-16LE').bytesize / 2).to eq(limit)
        expect(service).not_to have_received(:discard)
      end

      it 'keeps the original reply and removes the unused claim one UTF-16 code unit over the limit' do
        original = "x#{content}"
        message.content = original
        message.save!

        expect(message.reload.content).to eq(original)
        expect(SendReplyJob).to have_received(:perform_later).with(message.id)
        expect(service).to have_received(:discard).once do |token|
          expect { service.peek(token) }.to raise_error(service::Replay)
        end
      end
    end
  end

  it 'keeps creating the reply when Redis is unavailable' do
    allow(Redis::Alfred).to receive(:set).and_raise(Redis::CannotConnectError, 'Redis unavailable')
    allow(Redis::Alfred).to receive(:delete)
    enqueued_content = nil
    allow(SendReplyJob).to receive(:perform_later) do |message_id|
      enqueued_content = described_class.find(message_id).content
    end
    message = build(
      :message,
      message_type: :outgoing,
      content: 'Your order is here: https://umi.store/products/test-handle'
    )

    expect { message.save! }.not_to raise_error
    expect(message.reload.content).to eq('Your order is here: https://umi.store/products/test-handle')
    expect(enqueued_content).to eq('Your order is here: https://umi.store/products/test-handle')
    expect(SendReplyJob).to have_received(:perform_later).with(message.id)
  end

  it 'does not mint or rewrite when the runtime kill switch is enabled' do
    allow(Umi::Shopify::OrderLinkTokenService).to receive(:mint)
    message = build(
      :message,
      message_type: :outgoing,
      content: 'Your order is here: https://umi.store/products/test-handle'
    )

    with_modified_env 'UMI_SHOPIFY_ORDER_LINK_REWRITE_DISABLED' => 'true' do
      message.save!
    end

    expect(message.reload.content).to eq('Your order is here: https://umi.store/products/test-handle')
    expect(Umi::Shopify::OrderLinkTokenService).not_to have_received(:mint)
  end

  it 'does not rewrite incoming messages or private notes' do
    incoming = build(:message, content: 'https://umi.store/products/test-handle')
    private_note = build(:message, message_type: :outgoing, private: true, content: 'https://umi.store/products/test-handle')

    incoming.save!
    private_note.save!

    expect(incoming.reload.content).to eq('https://umi.store/products/test-handle')
    expect(private_note.reload.content).to eq('https://umi.store/products/test-handle')
  end

  it 'rewrites the derived HTML used for outbound email replies' do
    message = build(
      :message,
      message_type: :outgoing,
      content: 'Plain text fallback',
      content_attributes: {
        email: {
          html_content: {
            reply: '<p>Shop: https://umi.store/products/email-handle</p>',
            full: '<p>Shop: https://umi.store/products/email-handle</p>'
          }
        }
      }
    )

    message.save!

    expect(message.reload.content_attributes.to_json).to match(%r{umi\.store/products/email-handle\?umi_cw=})
  end
end
# rubocop:enable RSpec/SpecFilePathFormat, RSpec/DescribeMethod
