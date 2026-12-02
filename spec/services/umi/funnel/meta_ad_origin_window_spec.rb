# frozen_string_literal: true

require 'rails_helper'

# Meta allows promotional replies for up to seven days only from the first message after a Click-to-Messenger or
# Click-to-Direct ad tap. A false positive sends a promotional message Meta rejects or penalises, so every example
# here pins a case where the CRM export and the native reply composer must agree on the conservative answer.
RSpec.describe 'Umi::Funnel::MetaAdOriginWindow' do
  let(:account) { create(:account) }
  let(:channel) { create(:channel_facebook_page, account: account) }
  let(:inbox) { create(:inbox, account: account, channel: channel) }
  let(:contact) { create(:contact, account: account) }
  let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: inbox, source_id: 'psid-1') }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox) }
  let(:origin_at) { Time.iso8601('2026-10-01T02:00:00Z') }
  let(:ad_referral) { { 'source' => 'ADS', 'type' => 'OPEN_THREAD', 'ad_id' => '120252251820030415' } }
  let(:verified_channels) { 'messenger,instagram' }
  let(:origin_attributes) { { referral: ad_referral, meta_source_timestamp: origin_at.iso8601(3) } }
  # Rails persists the webhook a moment after Meta stamped it; the window must start from Meta's earlier clock.
  let(:origin) { incoming(origin_at + 2.seconds, content_attributes: origin_attributes) }

  around do |example|
    with_modified_env(UMI_META_AD_ORIGIN_7D_VERIFIED_CHANNELS: verified_channels) { example.run }
  end

  before do
    stub_request(:post, /graph.facebook.com/)
    stub_request(:post, 'https://waba.360dialog.io/v1/configs/webhook').to_return(status: 200, body: '{}')
    stub_request(:get, 'https://waba.360dialog.io/v1/configs/templates').to_return(status: 200, body: '{"waba_templates":[]}')
    allow(GlobalConfigService).to receive(:load).with('ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT', nil).and_return(nil)
    allow(GlobalConfigService).to receive(:load).with('ENABLE_INSTAGRAM_CHANNEL_HUMAN_AGENT', nil).and_return(nil)
  end

  def incoming(at, thread: conversation, **attributes)
    create(:message, account: account, inbox: thread.inbox, conversation: thread, message_type: :incoming, created_at: at,
                     source_id: "mid-#{SecureRandom.hex(4)}", **attributes)
  end

  def window_at(as_of, thread: conversation)
    Umi::Funnel::MessageWindow.new(conversation: thread, as_of: as_of).perform
  end

  def native_can_reply_at(as_of, thread: conversation)
    travel_to(as_of) { Conversation.find(thread.id).can_reply? }
  end

  describe '1. ordinary 24-hour window' do
    it 'closes an organic thread exactly 24 hours after the customer message, with no ad origin' do
      organic = incoming(origin_at, content_attributes: { meta_source_timestamp: origin_at.iso8601(3) })

      open = window_at(origin_at + 24.hours - 1.second)
      closed = window_at(origin_at + 24.hours)

      expect(open).to include(state: 'standard_open', can_reply: true, ad_origin_extension: 'none', ad_origin_message_id: nil,
                              ad_origin_at: nil, ad_origin_expires_at: nil, standard_window_source: 'channel_standard',
                              standard_expires_at: (organic.created_at + 24.hours).iso8601(6))
      expect(closed).to include(state: 'closed', reason: 'expired', can_reply: false, ad_origin_extension: 'none')
      expect(native_can_reply_at(origin_at + 24.hours - 1.second)).to be(true)
      expect(native_can_reply_at(origin_at + 24.hours)).to be(false)
    end
  end

  describe '2. verified qualifying ad origin' do
    it 'opens Messenger for seven days from the first ad message by Meta clock' do
      origin
      result = window_at(origin_at + 3.days)

      expect(result).to include(state: 'standard_open', can_reply: true, messaging_channel: 'messenger', ad_origin_extension: 'verified',
                                ad_origin_message_id: origin.id, ad_origin_at: origin_at.iso8601(6),
                                ad_origin_expires_at: (origin_at + 7.days).iso8601(6), standard_expires_at: (origin_at + 7.days).iso8601(6),
                                standard_window_source: 'ad_origin_7d')
      expect(native_can_reply_at(origin_at + 3.days)).to be(true)
    end

    context 'when only Messenger is verified on the inbox shared with Page-linked Instagram' do
      let(:verified_channels) { 'messenger' }
      let(:instagram_conversation) do
        create(:conversation, account: account, inbox: inbox, contact: contact,
                              contact_inbox: create(:contact_inbox, contact: contact, inbox: inbox, source_id: 'igsid-1'),
                              additional_attributes: { type: 'instagram_direct_message' })
      end

      it 'does not lend the Messenger entitlement to the Instagram thread' do
        origin
        incoming(origin_at + 2.seconds, thread: instagram_conversation, content_attributes: origin_attributes)

        messenger = window_at(origin_at + 3.days)
        instagram = window_at(origin_at + 3.days, thread: instagram_conversation)

        expect(messenger).to include(ad_origin_extension: 'verified', state: 'standard_open')
        expect(instagram).to include(messaging_channel: 'instagram', ad_origin_extension: 'unverified', ad_origin_expires_at: nil,
                                     state: 'closed', can_reply: false, standard_window_source: 'channel_standard')
        expect(instagram[:policy_revision]).not_to eq(messenger[:policy_revision])
        expect(native_can_reply_at(origin_at + 3.days, thread: instagram_conversation)).to be(false)
        expect(native_can_reply_at(origin_at + 3.days)).to be(true)
      end
    end

    context 'when only Instagram is verified on the shared inbox' do
      let(:verified_channels) { 'instagram' }

      it 'grants Page-linked Instagram and leaves Messenger on 24 hours' do
        conversation.update!(additional_attributes: { type: 'instagram_direct_message' })
        origin
        expect(window_at(origin_at + 3.days)).to include(messaging_channel: 'instagram', ad_origin_extension: 'verified', state: 'standard_open')

        conversation.update!(additional_attributes: {})
        expect(window_at(origin_at + 3.days)).to include(messaging_channel: 'messenger', ad_origin_extension: 'unverified', state: 'closed')
      end
    end

    context 'with a direct Instagram channel' do
      let(:channel) { create(:channel_instagram, account: account) }
      let(:verified_channels) { 'instagram' }

      it 'opens the verified seven-day window' do
        origin
        expect(window_at(origin_at + 3.days)).to include(messaging_channel: 'instagram', ad_origin_extension: 'verified',
                                                         standard_window_source: 'ad_origin_7d', state: 'standard_open')
        expect(native_can_reply_at(origin_at + 3.days)).to be(true)
      end
    end
  end

  describe '3. wrong or late ad touch' do
    [['organic', {}, {}], ['deleted', { deleted: true }, {}], ['recovered', { umi_recovered: true, external_created_at: '2026-10-01T02:00:00Z' }, {}],
     ['private', {}, { private: true }]].each do |kind, attributes, columns|
      it "keeps 24 hours from the later ad message after an earlier #{kind} incoming in the thread" do
        incoming(origin_at, content_attributes: attributes, **columns)
        late = incoming(origin_at + 2.hours, content_attributes: { referral: ad_referral, meta_source_timestamp: (origin_at + 2.hours).iso8601(3) })

        expect(window_at(origin_at + 26.hours - 1.second)).to include(can_reply: true, ad_origin_extension: 'none')
        expect(window_at(origin_at + 26.hours)).to include(can_reply: false, ad_origin_extension: 'none', ad_origin_expires_at: nil,
                                                           standard_expires_at: (late.created_at + 24.hours).iso8601(6))
        expect(native_can_reply_at(origin_at + 3.days)).to be(false)
      end
    end

    it 'treats an ad first message as unverified when a resolved earlier conversation exists on the contact thread' do
      earlier = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox, status: :resolved)
      incoming(origin_at - 1.day, thread: earlier)
      origin

      expect(window_at(origin_at + 25.hours)).to include(state: 'closed', can_reply: false, ad_origin_extension: 'unverified',
                                                         ad_origin_expires_at: nil, ad_origin_message_id: origin.id)
      expect(native_can_reply_at(origin_at + 25.hours)).to be(false)
    end

    it 'ignores later incoming on another conversation of the thread when it carries no earlier Meta clock' do
      origin
      later = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      incoming(origin_at + 1.day, thread: later, content_attributes: { meta_source_timestamp: (origin_at + 1.day).iso8601(3) })

      expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'verified', state: 'standard_open')
    end

    it 'fails closed when another conversation of the thread holds an earlier Meta clock delivered out of order' do
      origin
      later = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      incoming(origin_at + 1.day, thread: later, content_attributes: { meta_source_timestamp: (origin_at - 1.minute).iso8601(3) })

      expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'unverified', state: 'closed')
    end

    it 'fails closed when a later-stored incoming in the conversation carries an earlier Meta clock' do
      origin
      incoming(origin_at + 5.seconds, content_attributes: { meta_source_timestamp: (origin_at - 1.second).iso8601(3) })

      expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'unverified', state: 'closed', can_reply: false)
      expect(native_can_reply_at(origin_at + 3.days)).to be(false)
    end

    # Heal replay stores recovered history at heal time, so only its recorded source time can place it before the ad.
    context 'with healed history' do
      let(:sibling) { create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox) }

      { 'an earlier source time' => '2026-09-30T02:00:00Z', 'no source time' => nil,
        'an unparseable source time' => 'unknown' }.each do |description, source|
        it "fails closed on a healed message with #{description} in the same conversation" do
          origin
          incoming(origin_at + 1.hour, content_attributes: { umi_recovered: true, external_created_at: source }.compact)
          incoming(origin_at + 2.hours)

          # Recovered history without a source time also makes the chronology itself unknown.
          result = window_at(origin_at + 3.days)
          expect(result).to include(ad_origin_extension: 'unverified', ad_origin_expires_at: nil, can_reply: false)
          expect(result[:state]).not_to eq('standard_open')
          expect(native_can_reply_at(origin_at + 3.days)).to be(false)
        end

        it "fails closed on a healed message with #{description} in another conversation of the thread" do
          origin
          incoming(origin_at + 1.day, thread: sibling, content_attributes: { umi_recovered: true, external_created_at: source }.compact)

          expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'unverified', state: 'closed', can_reply: false)
          expect(native_can_reply_at(origin_at + 3.days)).to be(false)
        end
      end

      it 'keeps the ad origin verified when healed history is provably later than the ad message' do
        origin
        later = (origin_at + 1.hour).utc.iso8601
        incoming(origin_at + 2.hours, content_attributes: { umi_recovered: true, external_created_at: later })
        incoming(origin_at + 1.day, thread: sibling, content_attributes: { umi_recovered: true, external_created_at: later })
        incoming(origin_at + 1.day + 1.hour)

        expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'verified', state: 'standard_open')
      end
    end

    it 'does not let an out-of-range Meta clock in another conversation hide a valid earlier one' do
      origin
      sibling = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      incoming(origin_at + 1.day, thread: sibling, content_attributes: { meta_source_timestamp: '1970-01-20T08:13:20.000Z' })
      incoming(origin_at + 1.day + 1.minute, thread: sibling, content_attributes: { meta_source_timestamp: (origin_at - 1.minute).iso8601(3) })

      expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'unverified', state: 'closed')
    end

    it 'never treats a message from another conversation as the ad origin' do
      origin
      foreign = create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: contact_inbox)
      evaluator = Umi::Funnel::MetaAdOriginWindow.new(conversation: foreign, as_of: origin_at + 3.days, incoming: [origin],
                                                      entitlement: 'verified', siblings: [])

      expect(evaluator.perform(nil)).to include(ad_origin_extension: 'unverified', ad_origin_expires_at: nil)
    end

    [['deleted', { deleted: true }, {}], ['recovered', { umi_recovered: true, external_created_at: '2026-10-01T02:00:00Z' }, {}],
     ['private', {}, { private: true }], ['sourceless', {}, { source_id: nil }]].each do |kind, extra, columns|
      it "never grants seven days from a #{kind} ad message" do
        incoming(origin_at + 2.seconds, content_attributes: origin_attributes.merge(extra), **columns)
        follow_up = incoming(origin_at + 1.minute)

        result = window_at(origin_at + 3.days)
        expect(result).to include(ad_origin_extension: 'unverified', ad_origin_expires_at: nil, can_reply: false)
        expect(result[:standard_expires_at]).to eq((follow_up.created_at + 24.hours).iso8601(6))
        expect(native_can_reply_at(origin_at + 3.days)).to be(false)
      end
    end

    it 'does not infer an ad origin from the source-paid-ads label or promoted conversation attributes' do
      conversation.update!(custom_attributes: { 'meta_ad_id' => '120252251820030415', 'meta_ad_title' => 'Video_2' })
      conversation.update_labels(['source-paid-ads'])
      incoming(origin_at, content_attributes: { meta_source_timestamp: origin_at.iso8601(3) })

      expect(window_at(origin_at + 25.hours)).to include(ad_origin_extension: 'none', state: 'closed', can_reply: false)
    end

    it 'requires the OPEN_THREAD ad referral shape' do
      incoming(origin_at, content_attributes: { referral: ad_referral.merge('type' => 'PRODUCT'), meta_source_timestamp: origin_at.iso8601(3) })

      expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'none', state: 'closed')
    end

    context 'with a WhatsApp click-to-WhatsApp referral' do
      let(:channel) { create(:channel_whatsapp, account: account) }
      let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: inbox, source_id: '66812345678') }

      it 'stays on the WhatsApp 24-hour service window' do
        incoming(origin_at, content_attributes: { referral: ad_referral.merge('ctwa_clid' => 'clid-1'), meta_source_timestamp: origin_at.iso8601(3) })

        expect(window_at(origin_at + 25.hours)).to include(ad_origin_extension: 'none', ad_origin_message_id: nil, ad_origin_at: nil,
                                                           ad_origin_expires_at: nil, standard_window_source: 'channel_standard',
                                                           state: 'closed', can_reply: false)
        expect(native_can_reply_at(origin_at + 25.hours)).to be(false)
      end
    end
  end

  describe '4. missing entitlement, source clock or HUMAN_AGENT conflict' do
    context 'without a verified channel' do
      let(:verified_channels) { '' }

      it 'reports the ad origin as unverified and closes at 24 hours' do
        origin
        expect(window_at(origin_at + 25.hours)).to include(state: 'closed', can_reply: false, ad_origin_extension: 'unverified',
                                                           ad_origin_message_id: origin.id, ad_origin_at: origin_at.iso8601(6),
                                                           ad_origin_expires_at: nil, standard_window_source: 'channel_standard',
                                                           standard_expires_at: (origin.created_at + 24.hours).iso8601(6))
        expect(native_can_reply_at(origin_at + 25.hours)).to be(false)
      end

      it 'drops the unverified marker once even a seven-day window could not be open' do
        origin
        expect(window_at(origin_at + 7.days - 1.second)).to include(ad_origin_extension: 'unverified')
        expect(window_at(origin_at + 7.days)).to include(ad_origin_extension: 'none', ad_origin_message_id: nil, ad_origin_at: nil)
      end
    end

    {
      'absent (every message stored before live capture)' => nil,
      'in seconds rather than milliseconds' => '1970-01-20T08:13:20.000Z',
      'not in the captured format' => '2026-10-01T02:00:00Z',
      'later than the evaluation time' => '2026-10-20T02:00:00.000Z'
    }.each do |description, recorded|
      it "keeps 24 hours when the Meta source clock is #{description}" do
        incoming(origin_at, content_attributes: { referral: ad_referral, meta_source_timestamp: recorded }.compact)

        expect(window_at(origin_at + 25.hours)).to include(state: 'closed', can_reply: false, ad_origin_extension: 'unverified',
                                                           ad_origin_expires_at: nil, ad_origin_at: origin_at.iso8601(6))
        expect(native_can_reply_at(origin_at + 25.hours)).to be(false)
      end
    end

    it 'fails closed on Messenger while its HUMAN_AGENT flag would stamp every reply' do
      allow(GlobalConfigService).to receive(:load).with('ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT', nil).and_return(true)
      origin

      result = window_at(origin_at + 25.hours)
      expect(result).to include(ad_origin_extension: 'unverified', ad_origin_expires_at: nil, standard_window_source: 'channel_standard',
                                standard_expires_at: (origin.created_at + 24.hours).iso8601(6))
      expect(result[:state]).not_to eq('standard_open')
    end

    it 'checks the Messenger flag for Page-linked Instagram, not the direct Instagram flag' do
      conversation.update!(additional_attributes: { type: 'instagram_direct_message' })
      allow(GlobalConfigService).to receive(:load).with('ENABLE_INSTAGRAM_CHANNEL_HUMAN_AGENT', nil).and_return(true)
      origin
      expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'verified')

      allow(GlobalConfigService).to receive(:load).with('ENABLE_MESSENGER_CHANNEL_HUMAN_AGENT', nil).and_return(true)
      expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'unverified')
    end

    context 'with a direct Instagram channel' do
      let(:channel) { create(:channel_instagram, account: account) }

      it 'fails closed while the Instagram HUMAN_AGENT flag is on' do
        allow(GlobalConfigService).to receive(:load).with('ENABLE_INSTAGRAM_CHANNEL_HUMAN_AGENT', nil).and_return(true)
        origin

        result = window_at(origin_at + 25.hours)
        expect(result).to include(ad_origin_extension: 'unverified', ad_origin_expires_at: nil)
        expect(result[:state]).not_to eq('standard_open')
      end
    end
  end

  describe '5. first-message clock origin' do
    it 'starts from the Rails time when Meta stamped the message later than it was stored' do
      skewed = incoming(origin_at, content_attributes: { referral: ad_referral, meta_source_timestamp: (origin_at + 10.seconds).iso8601(3) })

      expect(window_at(origin_at + 3.days)).to include(ad_origin_extension: 'verified', ad_origin_message_id: skewed.id,
                                                       ad_origin_at: origin_at.iso8601(6), ad_origin_expires_at: (origin_at + 7.days).iso8601(6))
      expect(window_at(origin_at + 7.days)).to include(state: 'closed', can_reply: false)
    end

    it 'does not restart seven days from a second message twelve hours later' do
      origin
      incoming(origin_at + 12.hours, content_attributes: { meta_source_timestamp: (origin_at + 12.hours).iso8601(3) })

      expect(window_at(origin_at + 3.days)).to include(standard_expires_at: (origin_at + 7.days).iso8601(6), standard_window_source: 'ad_origin_7d',
                                                       ad_origin_expires_at: (origin_at + 7.days).iso8601(6))
    end

    it 'keeps the full ordinary window when a late message outlasts the ad window' do
      origin
      late = incoming(origin_at + 6.days + 12.hours)

      result = window_at(origin_at + 7.days + 1.hour)
      expect(result).to include(standard_expires_at: (late.created_at + 24.hours).iso8601(6), standard_window_source: 'channel_standard',
                                ad_origin_extension: 'verified', ad_origin_expires_at: (origin_at + 7.days).iso8601(6),
                                state: 'standard_open', can_reply: true)
      expect(native_can_reply_at(origin_at + 7.days + 1.hour)).to be(true)
    end
  end

  describe '6. exact deadline boundary' do
    it 'is open one second before the seven-day deadline and closed at it' do
      origin

      expect(window_at(origin_at + 7.days - 1.second)).to include(state: 'standard_open', can_reply: true)
      expect(window_at(origin_at + 7.days)).to include(state: 'closed', can_reply: false, reason: 'expired')
      expect(native_can_reply_at(origin_at + 7.days - 1.second)).to be(true)
      expect(native_can_reply_at(origin_at + 7.days)).to be(false)
    end
  end

  describe 'channel entitlement configuration' do
    ['whatsapp', 'messenger,', 'Messenger', 'messenger;instagram'].each do |value|
      context "with #{value.inspect}" do
        let(:verified_channels) { value }

        it 'fails loud in the CRM window and the native reply gate instead of silently enabling or disabling seven days' do
          expect { window_at(origin_at) }.to raise_error(ArgumentError, /UMI_META_AD_ORIGIN_7D_VERIFIED_CHANNELS/)
          expect { conversation.can_reply? }.to raise_error(ArgumentError, /UMI_META_AD_ORIGIN_7D_VERIFIED_CHANNELS/)
        end
      end
    end

    context 'with spacing around known channels' do
      let(:verified_channels) { ' messenger , instagram ' }

      it 'accepts the allowlist' do
        expect(Umi::Funnel::MetaAdOriginWindow.verified_channels).to eq(%w[messenger instagram])
      end
    end

    it 'changes the policy revision when the entitlement changes' do
      origin
      verified = window_at(origin_at + 3.days)
      disabled = with_modified_env(UMI_META_AD_ORIGIN_7D_VERIFIED_CHANNELS: '') { window_at(origin_at + 3.days) }

      expect(disabled[:policy_revision]).not_to eq(verified[:policy_revision])
    end
  end

  describe 'channels without a Meta ad window' do
    let(:channel) { create(:channel_line, account: account) }

    it 'reports no ad origin and no standard window source when unrestricted' do
      incoming(origin_at, content_attributes: origin_attributes)

      expect(window_at(origin_at + 3.days)).to include(state: 'unrestricted', ad_origin_extension: 'none', ad_origin_message_id: nil,
                                                       ad_origin_at: nil, ad_origin_expires_at: nil, standard_window_source: nil)
    end
  end

  it 'reports no standard window source before any incoming exists' do
    expect(window_at(origin_at)).to include(state: 'closed', reason: 'no_incoming', ad_origin_extension: 'none', standard_window_source: nil)
  end
end
