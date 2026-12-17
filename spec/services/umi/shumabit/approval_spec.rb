# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Shumabit::Approval do
  it 'reads only bare option numbers, after removing edge spaces and tabs' do
    { '1' => [1], '1+2' => [1, 2], '2,1' => [2, 1], " \t1+2 \t" => [1, 2], '1+2+3+4+5+6' => [1, 2, 3, 4, 5, 6],
      '1+1' => [1, 1] }.each do |text, options|
      expect(described_class.parse(text)).to have_attributes(options: options), text.inspect
    end
    ['ok 1', 'ok 482 1', '1 2', '1+2 thanks', '1 dress left', '2 items', '@shumabit 1', '0', '7', '1+', '+1', '1++2', '12',
     "1\n", "\n1", "1\r", "1\u2028", "1\u2029", "\t1\n", "1\u0000", "1\u00A0", '1+2+3+4+5+6+1', '', nil].each do |text|
      expect(described_class.parse(text)).to be_nil, text.inspect
    end
  end
end
