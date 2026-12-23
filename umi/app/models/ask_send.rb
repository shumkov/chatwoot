# frozen_string_literal: true

class Umi::AskSend < ApplicationRecord
  WEB_WIDGET_SAVED = 'web_widget_saved'

  self.table_name = 'umi_ask_sends'

  validates :state, inclusion: { in: %w[pending claimed sent failed refused fenced] }

  def receipt
    public_fields.merge(state: state, reason: reason, proof: proof.presence).compact
  end

  def reconciliation_receipt(message_attributes)
    fields = web_widget_saved? ? receipt : public_fields
    fields.merge(deleted: message_attributes.nil? || message_attributes['deleted'] == true)
  end

  def web_widget_saved?
    proof['type'] == WEB_WIDGET_SAVED
  end

  def record_message_failure!(external_error, rejection: nil)
    # The widget receipt proves a committed message even when a subsequent notification fails.
    return if web_widget_saved?

    rejection ||= 'provider_rejected' if external_error.present? && external_error != 'delivery_unconfirmed'
    update!(state: 'failed', reason: rejection || 'delivery_unconfirmed', operation_key: rejection ? nil : operation_key)
  end

  private

  def public_fields
    { go_ref: go_ref, message_id: message_id, account_id: account_id, conversation_id: conversation_id,
      inbox_id: inbox_id, contact_id: contact_id, content_sha256: content_sha256, created_at: created_at, sent_at: sent_at }.compact
  end
end
