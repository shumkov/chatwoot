# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Shumabit::SelectionOptions do
  let(:fixture) { JSON.parse(file_fixture('umi/shumabit_render_options.json').read) }
  let(:reply) { 'Yes, the linen top is available in M.' }
  let(:options) do
    { 'version' => 1, 'contact_id' => 55, 'tail_message_id' => 790, 'dropped' => 0,
      'items' => [{ 'kind' => 'reply', 'sha256' => Digest::SHA256.hexdigest(reply) },
                  { 'kind' => 'send-product', 'command' => '/send-product 123', 'sha256' => Digest::SHA256.hexdigest('/send-product 123') }] }
  end
  let(:marker) { { 'outcome' => 'reply', 'reply' => reply, 'options' => options } }

  # The bridge renders from the same file; both sides must produce these bytes exactly.
  it 'renders every shared fixture case byte for byte' do
    expect(fixture['cases'].length).to be >= 5
    fixture['cases'].each do |item|
      expect(item['options']).not_to have_key('code')
      expect(described_class.render_options(item['options'])).to eq(item['output']), item['name']
    end
  end

  # Line boundaries are normalised only for the scan, so CRLF, CR, U+2028 and U+2029 lines are scanned like LF lines.
  it 'gives every shared reserved-label case its verdict' do
    expect(fixture['scan'].length).to be >= 19
    fixture['scan'].each do |item|
      expect(described_class.reserved_label?(item['text'])).to eq(item['reserved']), item['name']
    end
  end

  it 'accepts strict version 1 options and refuses every other shape' do
    expect(described_class.valid?(options, marker)).to be(true)
    command = ->(kind, text) { { 'kind' => kind, 'command' => text, 'sha256' => Digest::SHA256.hexdigest(text) } }
    refused = [
      options.merge('extra' => 1), options.except('dropped'), options.merge('version' => '1'), options.merge('code' => '482'),
      options.merge('dropped' => 21), options.merge('dropped' => -1), options.merge('contact_id' => 0),
      options.merge('items' => []), options.merge('items' => options['items'] * 4),
      options.merge('items' => options['items'].reverse),
      options.merge('items' => [options['items'].first, command.call('draft-order-preview', '/send-product 123')]),
      options.merge('items' => [options['items'].first, options['items'].last.merge('sha256' => '0' * 64)]),
      options.merge('items' => [options['items'].first, options['items'].last.merge('note' => 'x')]),
      options.merge('items' => [options['items'].first, options['items'].last, command.call('send-product', '/send-product 456')]),
      options.merge('items' => [options['items'].first, command.call('gift-card-preview', "/gift-card paid\nbuyer: Test")]),
      options.merge('items' => [options['items'].first, command.call('gift-card-preview', '/gift-card preview')]),
      options.merge('items' => [options['items'].first, command.call('back-in-stock', '/back-in-stock 123  buyer@example.invalid')]),
      options.merge('items' => [options['items'].first, command.call('payment-qr', '/payment-qr invoice:12')]),
      options.merge('items' => [options['items'].first, command.call('draft-order-create', '/draft-order preview 123:1 market=TH')])
    ]
    refused.each { |value| expect(described_class.valid?(value, marker)).to be(false), value.inspect }
    expect(described_class.valid?(options, marker.merge('outcome' => 'needs_staff'))).to be(false)
  end

  it 'parses each command kind with its own parser and verb' do
    expect(described_class.command_kind('/send-product link https://umi.store/products/top?variant=1')).to eq('send-product')
    expect(described_class.command_kind('/draft-order preview 1:2 market=TH')).to eq('draft-order-preview')
    expect(described_class.command_kind('/draft-order 1:2 market=TH')).to eq('draft-order-create')
    expect(described_class.command_kind('/payment-qr order:42')).to eq('payment-qr')
    expect(described_class.command_kind('/back-in-stock 123 buyer@example.invalid')).to eq('back-in-stock')
    expect(described_class.command_kind("/gift-card preview\nbuyer: Test")).to eq('gift-card-preview')
    ["/gift-card confirm\nbuyer: Test", "/gift-card preview\n  ", '/draft-order 1:2', "/send-product 1\n/send-product 2", '/payment-qr draft:0']
      .each { |text| expect(described_class.command_kind(text)).to be_nil, text }
  end

  it 'parses only canonical contact fields and a positive decimal customer id' do
    expect(described_class.command_kind("/contact-save\nname: Test Buyer")).to eq('contact-save')
    expect(described_class.command_kind("/contact-save\nemail: Buyer@Example.Invalid\nphone: +66812345678")).to eq('contact-save')
    expect(described_class.command_kind('/customer-link 7712345678901')).to eq('customer-link')

    [
      '/contact-save', "/contact-save\nname: ", "/contact-save\n  name: Test", "/contact-save\nname: Test\n",
      "/contact-save\nname: #{'x' * 256}", "/contact-save\nname: One\nname: Two", "/contact-save\nname: Proposed actions",
      "/contact-save\nshipping: 123 Main", "/contact-save\nphone: 0812345678", "/contact-save\nphone: +66812345678 ",
      "/contact-save\nemail: test @example.invalid", "/contact-save\nemail: test@@example.invalid",
      "/contact-save\nemail: tes\0t@example.invalid", "/contact-save\r\nname: Test", "/contact-save\nname: Text\u2028extra",
      '/customer-link 0', '/customer-link 042', '/customer-link 42 name', '/customer-link gid://shopify/Customer/42', "/customer-link 42\n"
    ].each { |command| expect(described_class.command_kind(command)).to be_nil, command.inspect }
  end

  it 'checks the whole display against the options and refuses reserved labels in the head or the reply' do
    tail = "Reply to send:\n#{reply}\n\n#{described_class.render_options(options)}"
    expect(described_class.display_valid?("Shumabit draft\n\n#{tail}", marker)).to be(true)
    ["\n\n#{tail}", "Shumabit draft \n\n#{tail}", "Shumabit draft\n\n#{tail}\n", "Shumabit draft\n\n#{tail.sub('note: 1+2', 'note: 1')}",
     "Proposed actions:\n\n#{tail}", "Note\nnumbered ACTIONS\n\n#{tail}", "Note\n  3  \n\n#{tail}", "Note\r\n1+2\n\n#{tail}",
     "Note\u20281+2\n\n#{tail}"].each do |content|
      expect(described_class.display_valid?(content, marker)).to be(false), content.inspect
    end
    expect(described_class.display_valid?("1. First step\n2 items left\n\n#{tail}", marker)).to be(true)
    labelled = "Fine.\n1+2"
    labelled_options = options.merge('items' => [{ 'kind' => 'reply', 'sha256' => Digest::SHA256.hexdigest(labelled) }])
    labelled_marker = { 'outcome' => 'reply', 'reply' => labelled, 'options' => labelled_options }
    content = "Head\n\nReply to send:\n#{labelled}\n\n#{described_class.render_options(labelled_options)}"
    expect(described_class.display_valid?(content, labelled_marker)).to be(false)
  end

  it 'hashes the marker as canonical JSON with sorted keys, no whitespace and JavaScript numbers' do
    expect(described_class.canonical_json({ 'b' => [1.0, { 'z' => 'é/<', 'a' => nil }], 'a' => 2.5 }))
      .to eq('{"a":2.5,"b":[1,{"a":null,"z":"é/<"}]}')
  end
end
