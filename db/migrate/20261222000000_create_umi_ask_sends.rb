# frozen_string_literal: true

class CreateUmiAskSends < ActiveRecord::Migration[7.1]
  def change # rubocop:disable Metrics/MethodLength
    create_table :umi_ask_sends do |t|
      t.bigint :account_id, null: false
      t.string :go_ref, null: false
      t.string :fingerprint
      t.string :operation_key
      t.string :state, null: false
      t.string :reason
      t.jsonb :proof, default: {}, null: false
      t.bigint :message_id
      t.bigint :conversation_id
      t.bigint :contact_id
      t.bigint :inbox_id
      t.string :channel_type
      t.string :content_sha256
      t.string :recipient
      t.string :subject
      t.datetime :sent_at
      t.timestamps

      t.index :go_ref, unique: true
      t.index :message_id, unique: true
      # A definite failure clears the operation key. Uncertain attempts continue to reserve it.
      t.index :operation_key, unique: true
      t.index [:account_id, :created_at], where: 'message_id IS NOT NULL', name: 'index_umi_ask_sends_on_created_messages'
      t.index [:account_id, :sent_at], where: "state = 'sent'", name: 'index_umi_ask_sends_on_sent'
    end
  end
end
