require 'rails_helper'

RSpec.describe Umi::Shopify::ProductDelivery do
  let(:account) { create(:account) }
  let(:channel) { create(:channel_facebook_page, account: account) }
  let(:inbox) { create(:inbox, account: account, channel: channel) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:staff) { create(:user, account: account) }
  let(:bridge) { create(:user, account: account) }
  # Written from a signed-in session, as a real staff command note is.
  let(:source) do
    Umi::SignedInNoteProvenance.signed_in_sender(staff.id) do
      create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true, message_type: :outgoing,
                       content: '/send-product https://umi.store/products/top')
    end
  end
  let(:token) do
    Umi::Shopify::OrderLinkTokenService.mint(account_id: account.id, conversation_id: conversation.id, contact_id: conversation.contact_id)
  end
  let(:card) { { 'version' => 1, 'title' => 'Top', 'url' => "https://umi.store/products/top?umi_cw=#{token}", 'source_id' => source.id, 'requested_by' => staff.id } }
  # The shares endpoint records the one card row it created on the staff note; only that row is dispatched.
  let(:message) do
    row = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :outgoing, content: 'Top',
                           content_attributes: { 'umi_product_card' => card })
    source.update!(content_attributes: source.content_attributes.merge('umi_product_share_message_id' => row.id))
    row
  end

  before do
    allow(Facebook::Messenger::Subscriptions).to receive(:subscribe).and_return(true)
    allow(Facebook::Messenger::Bot).to receive(:deliver).and_return({ message_id: 'mid.card' }.to_json)
    allow(SendReplyJob).to receive(:perform_later)
    create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming)
    ENV['UMI_COMMERCE_BRIDGE_USER_ID'] = bridge.id.to_s
    ENV['UMI_COMMERCE_ACCOUNT_ID'] = account.id.to_s
    ENV['UMI_COMMERCE_META_INBOX_ID'] = inbox.id.to_s
  end

  around do |example|
    with_modified_env UMI_COMMERCE_BRIDGE_USER_ID: nil, UMI_COMMERCE_ACCOUNT_ID: nil, UMI_COMMERCE_META_INBOX_ID: nil do
      example.run
    end
  end

  it 'sends exactly one generic card with standard response policy and preserves provider acceptance' do
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
    end
    expect(Facebook::Messenger::Bot).to have_received(:deliver).once.with(
      hash_including(messaging_type: 'RESPONSE', message: { attachment: { type: 'template', payload: {
                       template_type: 'generic', elements: [{ title: 'Top', buttons: [{ type: 'web_url', url: card['url'], title: 'View product' }] }]
                     } } }), page_id: channel.page_id
    )
    expect(message.reload.source_id).to eq('mid.card')
    expect(message.content_attributes.dig('umi_product_delivery', 'state')).to eq('accepted')
  end

  it 'holds cards by default instead of delivering the text summary' do
    SendReplyJob.perform_now(message.id)
    expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
  end

  it 'records a Facebook SDK rejection as definite so the operator can retry' do
    allow(Facebook::Messenger::Bot).to receive(:deliver).and_raise(Facebook::Messenger::FacebookError.new('message' => 'Permission denied',
                                                                                                          'code' => 10))
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
    end
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('rejected')
    expect(message.status).to eq('failed')
  end

  it 'never replays a timeout or a duplicate job' do
    allow(Facebook::Messenger::Bot).to receive(:deliver).and_raise(Net::ReadTimeout)
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
      SendReplyJob.perform_now(message.id)
    end
    expect(Facebook::Messenger::Bot).to have_received(:deliver).once
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('ambiguous')
    expect(message.status).to eq('failed')
  end

  it 'keeps provider rejection definite and holds an expired standard window' do
    allow(Facebook::Messenger::Bot).to receive(:deliver).and_return({ error: { code: 10, message: 'Denied' } }.to_json)
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
    end
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('rejected')
    expect(message.status).to eq('failed')
    conversation.messages.incoming.each { |incoming| incoming.update!(created_at: 25.hours.ago) }
    message.update!(content_attributes: message.content_attributes.except('umi_product_delivery'))
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
    end
    expect(Facebook::Messenger::Bot).to have_received(:deliver).once
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
  end

  it 'routes Page-linked Instagram through its Page credentials with exactly one generic card call' do
    conversation.update!(additional_attributes: { type: 'instagram_direct_message' })
    allow(GlobalConfigService).to receive(:load).and_call_original
    allow(GlobalConfigService).to receive(:load).with('FB_APP_SECRET', '').and_return('app-secret')
    provider = instance_double(HTTParty::Response, parsed_response: { 'message_id' => 'ig.card' })
    allow(HTTParty).to receive(:post).and_return(provider)
    with_modified_env UMI_PRODUCT_CARDS_INSTAGRAM_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
    end
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('accepted'), message.external_error
    expect(HTTParty).to have_received(:post).once.with('https://graph.facebook.com/v21.0/me/messages',
                                                       hash_including(body: kind_of(String), headers: { 'Content-Type' => 'application/json' },
                                                                      query: hash_including(access_token: channel.page_access_token)))
    expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
    expect(message.reload.source_id).to eq('ig.card')
  end

  it 'encodes IG generic template elements and buttons as JSON instead of form fields' do
    conversation.update!(additional_attributes: { type: 'instagram_direct_message' })
    allow(GlobalConfigService).to receive(:load).and_call_original
    allow(GlobalConfigService).to receive(:load).with('FB_APP_SECRET', '').and_return('app-secret')
    card.merge!('image_url' => 'https://example.com/top.jpg', 'variant_title' => 'Beige / M')
    wire_request = nil
    provider = stub_request(:post, 'https://graph.facebook.com/v21.0/me/messages')
               .with(query: hash_including('access_token' => channel.page_access_token))
    provider.to_return do |request|
      wire_request = request
      { status: 200, body: { message_id: 'ig.card' }.to_json, headers: { 'Content-Type' => 'application/json' } }
    end
    with_modified_env UMI_PRODUCT_CARDS_INSTAGRAM_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
    end
    expect(wire_request).not_to be_nil, message.reload.external_error
    expect(wire_request.headers['Content-Type']).to eq('application/json')
    payload = JSON.parse(wire_request.body)
    expect(payload).to include('messaging_type' => 'RESPONSE')
    element = { 'title' => 'Top', 'image_url' => 'https://example.com/top.jpg', 'subtitle' => 'Beige / M',
                'buttons' => [{ 'type' => 'web_url', 'url' => card['url'], 'title' => 'View product' }] }
    expect(payload.dig('message', 'attachment', 'payload', 'elements')).to eq([element])
    expect(message.reload.source_id).to eq('ig.card')
    expect(message.content_attributes.dig('umi_product_delivery', 'state')).to eq('accepted')
  end

  it 'holds an expired or rebound attribution before any provider call' do
    message
    Umi::Shopify::OrderLinkTokenService.discard(token)
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
    end
    expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
  end

  it 'holds a command deleted after queueing and a mismatched service principal' do
    message
    signed = { Umi::SignedInNoteProvenance::KEY => staff.id }
    source.update!(content_attributes: signed.merge('deleted' => true))
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(message.id)
    end
    expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
    source.update!(content_attributes: signed)
    message.update!(content_attributes: message.content_attributes.except('umi_product_delivery'))
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true', UMI_COMMERCE_BRIDGE_USER_ID: '999999' do
      SendReplyJob.perform_now(message.id)
    end
    expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
  end

  # Author intervals only widen which earlier notes count as bridge drafts; a card is delivered for the live bridge user alone.
  it 'holds a card row written by an earlier author-interval user and delivers the live bridge user row' do
    earlier = create(:user, account: account)
    fence = 1.hour.ago.utc.iso8601
    # Written while the earlier user was the bridge, so only the live-user rule can refuse it.
    row = create(:message, account: account, inbox: inbox, conversation: conversation, sender: earlier, message_type: :outgoing, content: 'Top',
                           created_at: 2.hours.ago, content_attributes: { 'umi_product_card' => card })
    source.update!(content_attributes: source.content_attributes.merge('umi_product_share_message_id' => row.id))
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true',
                      UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: "#{earlier.id}@..#{fence},#{bridge.id}@#{fence}../linked" do
      SendReplyJob.perform_now(row.id)
      expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
      expect(row.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
      expect(row.external_error).to eq('Product share service principal mismatch.')
      SendReplyJob.perform_now(message.id)
    end
    expect(Facebook::Messenger::Bot).to have_received(:deliver).once
    expect(message.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('accepted')
  end

  it 'holds a card whose command note was not written from a signed-in session, with no provider call' do
    unsigned = create(:message, account: account, inbox: inbox, conversation: conversation, sender: staff, private: true,
                                message_type: :outgoing, content: '/send-product https://umi.store/products/top')
    legacy = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                              content: 'Top', content_attributes: { 'umi_product_card' => card.merge('source_id' => unsigned.id) })
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(legacy.id)
    end
    expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
    expect(legacy.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
    expect(legacy.external_error).to eq('Staff command is unavailable')
  end

  # Meta limits the generic template title and subtitle to 80 characters; a longer one is cut visibly, never the link.
  it 'cuts a long title and subtitle to 80 characters with an ellipsis and keeps the product link whole' do
    long = 'Linen wrap dress with tie waist and side pockets in a relaxed silhouette for warm days'
    variant = 'Sand / M (relaxed fit, mid-length, adjustable waist tie, two deep side pockets) extra'
    long_card = card.merge('title' => long, 'variant_title' => variant)
    card_message = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                                    content: 'Card', content_attributes: { 'umi_product_card' => long_card })
    source.update!(content_attributes: source.content_attributes.merge('umi_product_share_message_id' => card_message.id))
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(card_message.id)
    end
    expect(Facebook::Messenger::Bot).to have_received(:deliver) do |payload, **|
      element = payload.dig(:message, :attachment, :payload, :elements, 0)
      expect(element[:title]).to eq("#{long[0, 79]}…")
      expect(element[:subtitle]).to eq("#{variant[0, 79]}…")
      expect([element[:title], element[:subtitle]].map(&:length)).to eq([80, 80])
      expect(element[:buttons]).to eq([{ type: 'web_url', url: card['url'], title: 'View product' }])
    end
  end

  it 'never cuts the price out of the subtitle: only the variant is shortened' do
    variant = 'Sand / M (relaxed fit, mid-length, adjustable waist tie, two deep side pockets) extra'
    priced = card.merge('variant_title' => variant, 'price' => { 'amount' => '900.00', 'currency' => 'THB', 'market' => 'TH' })
    row = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                           content: 'Card', content_attributes: { 'umi_product_card' => priced })
    source.update!(content_attributes: source.content_attributes.merge('umi_product_share_message_id' => row.id))
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(row.id)
    end
    expect(Facebook::Messenger::Bot).to have_received(:deliver) do |payload, **|
      subtitle = payload.dig(:message, :attachment, :payload, :elements, 0, :subtitle)
      expect(subtitle).to end_with('… · 900.00 THB (TH)')
      expect(subtitle.length).to eq(80)
    end
  end

  # A token caller can create any outgoing row with card attributes that point at a real staff note. Only the row the
  # shares endpoint created for that note is the card staff asked for.
  it 'holds a card row that is not the share its staff note created' do
    message
    forged = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                              content: 'Top', content_attributes: { 'umi_product_card' => card.merge('title' => 'Other') })
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(forged.id)
    end
    expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
    expect(forged.reload.content_attributes.dig('umi_product_delivery', 'state')).to eq('held')
    expect(forged.external_error).to eq('Product card is not the share its staff note created.')
  end

  it 'holds a catalog selection on Messenger and Instagram, which have no product lists' do
    items = [{ 'title' => 'Top', 'variant_id' => '123', 'canonical_url' => 'https://umi.store/products/top' },
             { 'title' => 'Dress', 'variant_id' => '456', 'canonical_url' => 'https://umi.store/products/dress' }]
    row = create(:message, account: account, inbox: inbox, conversation: conversation, sender: bridge, message_type: :outgoing,
                           content: 'Catalog selection (2 items)', content_attributes: { 'umi_product_card' => {
                             'version' => 1, 'items' => items, 'source_id' => source.id, 'requested_by' => staff.id
                           } })
    with_modified_env UMI_PRODUCT_CARDS_FACEBOOK_ENABLED: 'true' do
      SendReplyJob.perform_now(row.id)
    end
    expect(Facebook::Messenger::Bot).not_to have_received(:deliver)
    expect(row.reload.content_attributes['umi_product_delivery']).to eq('state' => 'held')
    expect(row.external_error).to eq('Multi-product catalog lists are only supported on WhatsApp Cloud.')
  end
end
