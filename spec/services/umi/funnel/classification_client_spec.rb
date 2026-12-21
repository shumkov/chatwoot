# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Funnel::ClassificationClient do
  let(:decision) do
    { 'status' => 'not_sales', 'topics' => [{ 'label' => 'collaboration_request', 'evidence_message_ids' => [1] }],
      'roles' => [], 'reason' => 'Creator pitch', 'evidence_message_ids' => [1], 'collaboration_offer' => '' }
  end

  around do |example|
    with_modified_env UMI_FUNNEL_CLASSIFIER_API_KEY: 'synthetic', UMI_FUNNEL_CLASSIFIER_API_BASE: 'https://proxy.example.test/v1',
                      UMI_FUNNEL_CLASSIFIER_MODEL: 'gpt-6-sol', UMI_FUNNEL_CLASSIFIER_INPUT_MAX_BYTES: '500000' do
      example.run
    end
  end

  it 'avoids the OpenAI uniqueItems schema rejection while retaining strict output and bounded requests' do
    original_key = RubyLLM.config.openai_api_key
    request = stub_request(:post, 'https://proxy.example.test/v1/chat/completions').with do |http|
      body = JSON.parse(http.body)
      properties = body.dig('response_format', 'json_schema', 'schema', 'properties')
      expect(properties.dig('topics', 'items', 'properties', 'label', 'enum')).to include('recruitment', 'collaboration_request')
      expect(properties.dig('roles', 'items', 'properties', 'role', 'enum')).not_to include('recruitment', 'collaboration_request')
      %w[topics roles].each do |field|
        evidence = properties.dig(field, 'items', 'properties', 'evidence_message_ids')
        expect(evidence).to include('type' => 'array', 'minItems' => 1)
        expect(evidence).not_to have_key('uniqueItems')
      end
      body['model'] == 'gpt-6-sol' && body['max_completion_tokens'] == 2048 && !body.key?('tools') &&
        body.dig('response_format', 'json_schema', 'strict') == true && body['messages'].last['content'].include?('Hello')
    end.to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: {
      id: 'synthetic', object: 'chat.completion', model: 'gpt-6-sol',
      choices: [{ index: 0, message: { role: 'assistant', content: { status: 'engaged', topics: [], reason: 'Greeting',
                                                                     evidence_message_ids: [1], roles: [],
                                                                     collaboration_offer: '' }.to_json }, finish_reason: 'stop' }],
      usage: { prompt_tokens: 10, completion_tokens: 10, total_tokens: 20 }
    }.to_json)

    expect(described_class.new.classify(messages: [{ id: 1, text: 'Hello' }])).to include('status' => 'engaged')
    expect(request).to have_been_requested.once
    expect(RubyLLM.config.openai_api_key).to eq(original_key)
  end

  it 'requires a string offer in the provider schema' do
    schema = described_class::SCHEMA.fetch(:schema)
    expect(schema.dig(:properties, :collaboration_offer)).to eq(type: 'string')
    expect(schema.fetch(:required)).to include('collaboration_offer')
  end

  %w[status topics roles].each do |field|
    it "rejects duplicate #{field} evidence locally even though the provider cannot enforce uniqueness" do
      decision.merge!('status' => 'engaged', 'topics' => [])
      if field == 'status'
        decision['evidence_message_ids'] = [1, 1]
      else
        key, value = field == 'topics' ? %w[label intent-product-details] : %w[role umi_influencer]
        decision[field] = [{ key => value, 'evidence_message_ids' => [1, 1] }]
      end

      expect { described_class.validate!(decision, incoming_ids: [1], fresh_evidence_ids: [1]) }
        .to raise_error(described_class::InvalidDecision)
    end
  end

  it 'normalizes a safe collaboration summary and caps it at 120 characters' do
    decision['collaboration_offer'] = "  Offers\n\t two videos\u00a0 in exchange for a gifted dress.  "
    result = described_class.validate!(decision, incoming_ids: [1])
    expect(result['collaboration_offer']).to eq('Offers two videos in exchange for a gifted dress.')

    decision['collaboration_offer'] = 'Offers styling content and a runway appearance in exchange for a gifted collection for a seasonal campaign ' \
                                      'or editorial shoot'
    expect(described_class.validate!(decision, incoming_ids: [1])['collaboration_offer']).to eq(decision['collaboration_offer'][0, 120].rstrip)
  end

  [
    'https://example.test/work', '//example.test/work', 'example.com/work', 'www.creator.test',
    'name@example.test', 'name＠example.test', '@creator', '+66 (0) 81 234 5678', '081.234.5678',
    '฿1,200', '1 200 THB', '1,200 baht', 'USD 25', 'USD25', '1200THB', '$25', '25 US dollars', 'five hundred baht',
    'fee of 25 per post',
    'Creator offers 2 Instagram reels for 3,000 plus free outfits', 'for 3k', 'for 5000 and product credit',
    '500 bath per reel', 'asks 1500B for a story', '2500 per reel', 'asks 1,200 for one TikTok video', '2000 rupees per post',
    'five hundred bath', '80 bht', 'fifty bucks', '75 rupees',
    '１２３－４５６－７８９０', "example.\u200Bcom"
  ].each do |unsafe|
    it "drops a summary containing #{unsafe.inspect} before it can be persisted" do
      decision['collaboration_offer'] = "#{'Offers styling content for a seasonal campaign. ' * 3}#{unsafe}"
      expect(described_class.validate!(decision, incoming_ids: [1])['collaboration_offer']).to eq('')
    end
  end

  it 'discards a summary without an eligible collaboration topic' do
    decision.merge!('topics' => [], 'collaboration_offer' => 'Offers a video for a gifted dress.')
    expect(described_class.validate!(decision, incoming_ids: [1])['collaboration_offer']).to eq('')
  end

  it 'requires a string summary in the structured decision' do
    expect { described_class.validate!(decision.except('collaboration_offer'), incoming_ids: [1]) }.to raise_error(described_class::InvalidDecision)
    decision['collaboration_offer'] = nil
    expect { described_class.validate!(decision, incoming_ids: [1]) }.to raise_error(described_class::InvalidDecision)
  end

  it 'does not retry a timed-out inference' do
    request = stub_request(:post, 'https://proxy.example.test/v1/chat/completions').to_timeout
    expect { described_class.new.classify(messages: []) }.to raise_error(Faraday::ConnectionFailed) do |error|
      expect(error.wrapped_exception).to be_a(Net::OpenTimeout)
    end
    expect(request).to have_been_requested.once
  end

  it 'measures the complete serialized provider body including wrappers and multilingual escaping' do
    input = { messages: [{ id: 1, text: "สวัสดี</script>\nhello" }] }
    observed = nil
    stub_request(:post, 'https://proxy.example.test/v1/chat/completions').with do |http|
      observed = http.body.bytesize
      true
    end.to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: {
      id: 'synthetic', object: 'chat.completion', model: 'gpt-6-sol',
      choices: [{ index: 0, message: { role: 'assistant', content: '{}' }, finish_reason: 'stop' }]
    }.to_json)
    measured = described_class.request_bytes(input)
    described_class.new.classify(input)
    expect(measured).to eq(observed)
  end
end
