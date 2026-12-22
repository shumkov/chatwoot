# frozen_string_literal: true

class Umi::AskSend < ApplicationRecord
  self.table_name = 'umi_ask_sends'

  validates :state, inclusion: { in: %w[pending claimed sent failed refused fenced] }

  def receipt
    public_fields.merge(state: state, reason: reason, proof: proof.presence).compact
  end

  def reconciliation_receipt(message_attributes)
    public_fields.merge(deleted: message_attributes.nil? || message_attributes['deleted'] == true)
  end

  private

  def public_fields
    { go_ref: go_ref, message_id: message_id, account_id: account_id, conversation_id: conversation_id,
      inbox_id: inbox_id, contact_id: contact_id, content_sha256: content_sha256, created_at: created_at, sent_at: sent_at }.compact
  end
end
