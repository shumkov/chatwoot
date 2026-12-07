require 'rails_helper'

RSpec.describe Umi::Shopify::WhatsappCatalogs do
  around do |example|
    with_modified_env(UMI_WHATSAPP_CATALOG_IDS: nil) { example.run }
  end

  it 'maps each inbox to its own catalog, ignoring spaces around commas and colons' do
    with_modified_env UMI_WHATSAPP_CATALOG_IDS: ' 10 : 987654321098765 , 3:123456789012345 ' do
      expect(described_class.catalog_id_for(10)).to eq('987654321098765')
      expect(described_class.catalog_id_for(3)).to eq('123456789012345')
      expect(described_class.catalog_id_for(2)).to be_nil
    end
  end

  it 'configures no catalog when the variable is absent or empty' do
    expect(described_class.catalog_id_for(10)).to be_nil
    with_modified_env UMI_WHATSAPP_CATALOG_IDS: '' do
      expect(described_class.mapping).to eq({})
    end
  end

  # A typo must not send a customer a card from the wrong catalog, so any malformed pair disables every catalog.
  it 'fails closed for every inbox when any pair is malformed or an inbox repeats' do
    allow(Rails.logger).to receive(:warn)
    ['10:123,', ',10:123', '010:123', '10:0', '10:-5', '0:123', '10:abc', '10', '10:123:4', '10:123;3:456',
     '10:123,10:456', '10:1 2'].each do |list|
      with_modified_env UMI_WHATSAPP_CATALOG_IDS: "3:999,#{list}" do
        expect(described_class.mapping).to eq({}), "expected #{list.inspect} to fail closed"
        expect(described_class.catalog_id_for(3)).to be_nil
      end
    end
    expect(Rails.logger).to have_received(:warn).at_least(:once)
  end

  it 'reads the environment on every call instead of keeping the first value' do
    with_modified_env UMI_WHATSAPP_CATALOG_IDS: '10:111' do
      expect(described_class.catalog_id_for(10)).to eq('111')
    end
    with_modified_env UMI_WHATSAPP_CATALOG_IDS: '10:222' do
      expect(described_class.catalog_id_for(10)).to eq('222')
    end
  end
end
