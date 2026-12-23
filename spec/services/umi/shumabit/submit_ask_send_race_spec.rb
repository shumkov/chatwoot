# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Shumabit::SubmitAskSend, type: :model do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:sender) { create(:user, account: account) }
  let(:inbox) { create(:inbox, :with_email, account: account) }

  after do
    Umi::AskSend.where(account_id: account.id).delete_all
    perform_enqueued_jobs(only: ActiveRecord::DestroyAssociationAsyncJob) do
      account.conversations.destroy_all
      account.contacts.destroy_all
      account.destroy!
      sender.destroy!
    end
  end

  it 'serializes concurrent sends at the cap and persists the losing reference' do
    payloads = Array.new(2) do |index|
      contact = create(:contact, :with_email, account: account)
      { 'go_ref' => "ask:Cap#{index}", 'kind' => 'email_new', 'target' => { 'contact_id' => contact.id, 'inbox_id' => inbox.id },
        'recipient' => contact.email, 'subject' => 'Your order', 'body' => 'Hello there.' }
    end
    starting = Queue.new
    with_modified_env('UMI_COMMERCE_BRIDGE_USER_ID' => sender.id.to_s, 'UMI_BRIDGE_PUBLIC_SEND_GUARD' => 'true',
                      'UMI_SHUMABIT_ASK_SEND_INBOX_IDS' => inbox.id.to_s, 'UMI_SHUMABIT_ASK_SEND_HOURLY_CAP' => '1') do
      threads = payloads.map do |payload|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            starting.pop(timeout: 10)
            described_class.new(account: Account.find(account.id), sender: sender, payload: payload).perform
          end
        end
      end
      2.times { starting << true }
      receipts = threads.map(&:value)
      expect(receipts.pluck(:state)).to contain_exactly('pending', 'refused')
      expect(receipts.pluck(:reason).compact).to eq(['hourly_cap'])
    end
    expect(account.messages.outgoing.count).to eq(1)
  end
end
