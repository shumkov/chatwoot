require 'rails_helper'

RSpec.describe Umi::Shopify::CloudProductDelivery do
  let(:account) { create(:account) }
  let(:channel) { create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:conversation) { create(:conversation, account: account, inbox: channel.inbox) }
  let(:staff) { create(:user, account: account) }
  let(:bridge) { create(:user, account: account) }
  # Written from a signed-in session, as a real staff command note is.
  let(:source) do
    Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
      create(:message, account: account, inbox: channel.inbox, conversation: conversation, sender: staff, private: true,
                       message_type: :outgoing, content: '/send-product 123')
    end
  end
  let!(:incoming) { create(:message, account: account, inbox: channel.inbox, conversation: conversation, message_type: :incoming) }
  let(:token) do
    Umi::Shopify::OrderLinkTokenService.mint(
      account_id: account.id, conversation_id: conversation.id, contact_id: conversation.contact_id
    )
  end
  let(:url) { "https://umi.store/products/top?variant=123&umi_cw=#{token}" }
  let(:card) do
    { 'version' => 1, 'title' => 'Top', 'variant_id' => '123', 'variant_title' => 'Black / S',
      'image_url' => 'https://cdn.example.com/top.jpg', 'url' => url, 'source_id' => source.id, 'requested_by' => staff.id }
  end
  # The shares endpoint records the one card row it created on the staff note; only that row is dispatched.
  let(:message) do
    row = create(:message, account: account, inbox: channel.inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                           content: "Top\nBlack / S\n#{url}", content_attributes: { 'umi_product_card' => card })
    source.update!(content_attributes: source.content_attributes.merge('umi_product_share_message_id' => row.id))
    row
  end

  before do
    allow(SendReplyJob).to receive(:perform_later)
    ENV['UMI_COMMERCE_BRIDGE_USER_ID'] = bridge.id.to_s
    ENV['UMI_COMMERCE_ACCOUNT_ID'] = account.id.to_s
    ENV['UMI_COMMERCE_CLOUD_INBOX_ID'] = channel.inbox.id.to_s
  end

  around do |example|
    with_modified_env UMI_COMMERCE_BRIDGE_USER_ID: nil, UMI_COMMERCE_ACCOUNT_ID: nil,
                      UMI_COMMERCE_CLOUD_INBOX_ID: nil, UMI_COMMERCE_CLOUD_INBOX_IDS: nil, UMI_PRODUCT_SHARES_CLOUD_ENABLED: nil do
      example.run
    end
  end

  it 'holds by default and never falls through to the ordinary text sender' do
    provider = channel.provider_service
    allow(Whatsapp::Providers::WhatsappCloudService).to receive(:new).and_return(provider)
    allow(provider).to receive(:send_product_share)
    Whatsapp::SendOnWhatsappService.new(message: message).perform
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
    expect(provider).not_to have_received(:send_product_share)
  end

  it 'sends one attributed Cloud image share only inside the reply window, then suppresses duplicate jobs' do
    provider = channel.provider_service
    allow(Whatsapp::Providers::WhatsappCloudService).to receive(:new).and_return(provider)
    allow(provider).to receive(:send_product_share).and_return('message_id' => 'wamid.share')
    with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true' do
      2.times { Whatsapp::SendOnWhatsappService.new(message: message).perform }
    end
    expect(message.reload.source_id).to eq('wamid.share')
    expect(message.content_attributes.dig('umi_product_delivery', 'state')).to eq('accepted')
    expect(provider).to have_received(:send_product_share).once
  end

  it 'sends from a Cloud inbox named in the inbox list even when the single inbox id points elsewhere' do
    provider = channel.provider_service
    allow(Whatsapp::Providers::WhatsappCloudService).to receive(:new).and_return(provider)
    allow(provider).to receive(:send_product_share).and_return('message_id' => 'wamid.share')
    other = channel.inbox.id + 1000
    with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true', UMI_COMMERCE_CLOUD_INBOX_ID: other.to_s,
                      UMI_COMMERCE_CLOUD_INBOX_IDS: "#{other},#{channel.inbox.id}" do
      Whatsapp::SendOnWhatsappService.new(message: message).perform
    end
    expect(message.reload.source_id).to eq('wamid.share')
    expect(provider).to have_received(:send_product_share).once
  end

  it 'holds a Cloud inbox the inbox list leaves out even when the single inbox id names it' do
    provider = channel.provider_service
    allow(Whatsapp::Providers::WhatsappCloudService).to receive(:new).and_return(provider)
    allow(provider).to receive(:send_product_share)
    with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true', UMI_COMMERCE_CLOUD_INBOX_IDS: (channel.inbox.id + 1000).to_s do
      Whatsapp::SendOnWhatsappService.new(message: message).perform
    end
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
    expect(message.external_error).to eq('Product share service principal mismatch.')
    expect(provider).not_to have_received(:send_product_share)
  end

  # Author intervals only widen which earlier notes count as bridge drafts; a share is delivered for the live bridge user alone.
  it 'holds a share row written by an earlier author-interval user and delivers the live bridge user row' do
    provider = channel.provider_service
    allow(Whatsapp::Providers::WhatsappCloudService).to receive(:new).and_return(provider)
    allow(provider).to receive(:send_product_share).and_return('message_id' => 'wamid.share')
    earlier = create(:user, account: account)
    fence = 1.hour.ago.utc.iso8601
    # Written while the earlier user was the bridge, so only the live-user rule can refuse it.
    row = create(:message, account: account, inbox: channel.inbox, conversation: conversation, sender: earlier, message_type: :outgoing,
                           content: "Top\nBlack / S\n#{url}", created_at: 2.hours.ago, content_attributes: { 'umi_product_card' => card })
    source.update!(content_attributes: source.content_attributes.merge('umi_product_share_message_id' => row.id))
    with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true',
                      UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: "#{earlier.id}@..#{fence},#{bridge.id}@#{fence}../linked" do
      Whatsapp::SendOnWhatsappService.new(message: row).perform
      expect(provider).not_to have_received(:send_product_share)
      expect(row.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
      expect(row.external_error).to eq('Product share service principal mismatch.')
      Whatsapp::SendOnWhatsappService.new(message: message).perform
    end
    expect(provider).to have_received(:send_product_share).once
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('accepted')
  end

  it 'holds when the WhatsApp session has expired' do
    incoming.update!(created_at: 25.hours.ago)
    provider = channel.provider_service
    allow(Whatsapp::Providers::WhatsappCloudService).to receive(:new).and_return(provider)
    allow(provider).to receive(:send_product_share)
    with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true' do
      Whatsapp::SendOnWhatsappService.new(message: message).perform
    end
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
    expect(provider).not_to have_received(:send_product_share)
  end

  it 'uses one cta_url card with the product image and the attributed link behind its button when no catalog is configured' do
    service = channel.provider_service
    requests = []
    allow(HTTParty).to receive(:post) do |_url, options|
      requests << JSON.parse(options.fetch(:body))
      instance_double(HTTParty::Response, success?: true, parsed_response: { 'messages' => [{ 'id' => 'wamid.share' }] })
    end
    expect(service.send_product_share('66123456789', message)).to eq('message_id' => 'wamid.share', 'format' => 'cta_url')
    expect(requests.last['type']).to eq('interactive')
    expect(requests.last['messaging_account_id']).to eq(channel.provider_config['business_account_id'])
    interactive = requests.last.fetch('interactive')
    expect(interactive).to include('type' => 'cta_url', 'header' => { 'type' => 'image', 'image' => { 'link' => card['image_url'] } })
    expect(interactive.dig('action', 'parameters')).to eq('display_text' => 'View product', 'url' => url)
    expect(interactive.dig('body', 'text')).not_to include('umi_cw')
    expect(requests.length).to eq(1)
  end

  it 'uses one cta_url card without an image header when the image is unavailable' do
    message.update!(content_attributes: { 'umi_product_card' => card.except('image_url') })
    service = channel.provider_service
    requests = []
    allow(HTTParty).to receive(:post) do |_url, options|
      requests << JSON.parse(options.fetch(:body))
      instance_double(HTTParty::Response, success?: true, parsed_response: { 'messages' => [{ 'id' => 'wamid.share' }] })
    end
    expect(service.send_product_share('66123456789', message)).to eq('message_id' => 'wamid.share', 'format' => 'cta_url')
    expect(requests.last['type']).to eq('interactive')
    expect(requests.last['messaging_account_id']).to eq(channel.provider_config['business_account_id'])
    expect(requests.last.fetch('interactive')).to include('type' => 'cta_url')
    expect(requests.last.fetch('interactive')).not_to have_key('header')
    expect(requests.last.dig('interactive', 'action', 'parameters', 'url')).to eq(url)
    expect(requests.length).to eq(1)
  end

  [
    ['rejection', false, { 'error' => { 'message' => 'Denied', 'code' => 10 } }, 'rejected'],
    ['missing message ID', true, { 'messages' => [] }, 'ambiguous'],
    ['malformed response', false, '<html>Unavailable</html>', 'ambiguous']
  ].each do |description, success, payload, expected|
    it "records #{description} through the actual Cloud adapter without replaying the request" do
      allow(HTTParty).to receive(:post).and_return(instance_double(HTTParty::Response, success?: success, parsed_response: payload))
      with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true' do
        2.times { Whatsapp::SendOnWhatsappService.new(message: message).perform }
      end
      expect(HTTParty).to have_received(:post).once
      expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq(expected)
      expect(message.status).to eq('failed')
      expect(message.source_id).to be_nil
    end
  end

  it 'does not replay a Cloud HTTP timeout whose acceptance cannot be known' do
    allow(HTTParty).to receive(:post).and_raise(Net::ReadTimeout)
    with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true' do
      2.times { Whatsapp::SendOnWhatsappService.new(message: message).perform }
    end
    expect(HTTParty).to have_received(:post).once
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('ambiguous')
    expect(message.status).to eq('failed')
  end

  it 'records which card was sent and the catalog fallback code, without the raw Meta error, on the row' do
    responses = [
      instance_double(HTTParty::Response, success?: false, code: 400, parsed_response: { 'error' => {
                        'code' => 131_009, 'message' => '(#131009) Parameter value is not valid',
                        'error_data' => { 'details' => 'Product not found in catalog' }
                      } }),
      instance_double(HTTParty::Response, success?: true, code: 200, parsed_response: { 'messages' => [{ 'id' => 'wamid.share' }] })
    ]
    allow(HTTParty).to receive(:post) { responses.shift }
    with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true', UMI_WHATSAPP_CATALOG_IDS: "#{channel.inbox.id}:987654321" do
      Whatsapp::SendOnWhatsappService.new(message: message).perform
    end
    expect(message.reload.source_id).to eq('wamid.share')
    expect(message.content_attributes['umi_product_delivery']).to eq('state' => 'accepted', 'format' => 'cta_url_fallback',
                                                                     'fallback_code' => 131_009)
  end

  it 'shows staff the actionable Meta detail when a card is rejected' do
    allow(HTTParty).to receive(:post).and_return(
      instance_double(HTTParty::Response, success?: false, code: 400, parsed_response: { 'error' => {
                        'code' => 131_026, 'message' => 'Message undeliverable', 'error_data' => { 'details' => 'Receiver is incapable' }
                      } })
    )
    with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true' do
      Whatsapp::SendOnWhatsappService.new(message: message).perform
    end
    expect(message.reload.status).to eq('failed')
    expect(message.external_error).to eq('Message undeliverable — Receiver is incapable')
    expect(message.content_attributes['umi_product_delivery']).to eq('state' => 'rejected', 'format' => 'cta_url')
  end

  context 'with a catalog selection' do
    let(:selection_source) do
      Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
        create(:message, account: account, inbox: channel.inbox, conversation: conversation, sender: staff, private: true,
                         message_type: :outgoing, content: '/send-product 123 https://umi.store/products/dress?variant=456')
      end
    end
    let(:items) do
      [{ 'title' => 'Top', 'variant_id' => '123', 'variant_title' => 'Black / S', 'canonical_url' => 'https://umi.store/products/top?variant=123' },
       { 'title' => 'Dress', 'variant_id' => '456', 'canonical_url' => 'https://umi.store/products/dress?variant=456' }]
    end
    let(:selection) do
      row = create(:message, account: account, inbox: channel.inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                             content: 'Catalog selection (2 items)', content_attributes: { 'umi_product_card' => {
                               'version' => 1, 'items' => items, 'source_id' => selection_source.id, 'requested_by' => staff.id
                             } })
      selection_source.update!(content_attributes: selection_source.content_attributes.merge('umi_product_share_message_id' => row.id))
      row
    end

    it 'holds it with no provider call when the inbox has no catalog' do
      allow(HTTParty).to receive(:post)
      with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true' do
        Whatsapp::SendOnWhatsappService.new(message: selection).perform
      end
      expect(selection.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
      expect(selection.external_error).to eq('WhatsApp catalog is not configured for this inbox.')
      expect(HTTParty).not_to have_received(:post)
    end

    it 'sends one product list without an attributed link and records its format' do
      requests = []
      allow(HTTParty).to receive(:post) do |_url, options|
        requests << JSON.parse(options.fetch(:body))
        instance_double(HTTParty::Response, success?: true, code: 200, parsed_response: { 'messages' => [{ 'id' => 'wamid.list' }] })
      end
      with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true', UMI_WHATSAPP_CATALOG_IDS: "#{channel.inbox.id}:987654321" do
        2.times { Whatsapp::SendOnWhatsappService.new(message: selection).perform }
      end
      expect(requests.length).to eq(1)
      expect(requests.last.dig('interactive', 'type')).to eq('product_list')
      expect(selection.reload.source_id).to eq('wamid.list')
      expect(selection.content_attributes['umi_product_delivery']).to eq('state' => 'accepted', 'format' => 'product_list')
    end

    it 'holds a list whose items no longer match the staff note' do
      allow(HTTParty).to receive(:post)
      card = selection.content_attributes['umi_product_card']
      selection.update!(content_attributes: { 'umi_product_card' => card.merge('items' => items.reverse) })
      with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true', UMI_WHATSAPP_CATALOG_IDS: "#{channel.inbox.id}:987654321" do
        Whatsapp::SendOnWhatsappService.new(message: selection).perform
      end
      expect(selection.reload.external_error).to eq('Products do not match command')
      expect(HTTParty).not_to have_received(:post)
    end

    # Only a true catalog selection goes without an attributed link; anything else still needs a valid umi_cw link.
    it 'holds a card that carries a link or a single item instead of skipping attribution' do
      allow(HTTParty).to receive(:post)
      card = selection.content_attributes['umi_product_card']
      [card.merge('url' => 'https://umi.store/products/top'), card.merge('items' => items.first(1))].each do |changed|
        selection.update!(content_attributes: { 'umi_product_card' => changed })
        with_modified_env UMI_PRODUCT_SHARES_CLOUD_ENABLED: 'true', UMI_WHATSAPP_CATALOG_IDS: "#{channel.inbox.id}:987654321" do
          Whatsapp::SendOnWhatsappService.new(message: selection).perform
        end
        expect(selection.reload.external_error).to eq('Product attribution is unavailable.')
      end
      expect(HTTParty).not_to have_received(:post)
    end
  end
end
