# frozen_string_literal: true

# UMI patch: removes contact details from every website widget JSON response.
# See Umi::VisitorContactPayload.
module Umi::VisitorContactBoundary
  extend ActiveSupport::Concern

  included do
    after_action :hide_contact_details
  end

  private

  def hide_contact_details
    return unless response.media_type == 'application/json' && response.body.present?

    response.body = visitor_payload(JSON.parse(response.body)).to_json
  end

  # The contact endpoint answers with the contact itself; an error body has none.
  def visitor_payload(body)
    return Umi::VisitorContactPayload.filter(body) unless is_a?(Api::V1::Widget::ContactsController) && response.successful?

    Umi::VisitorContactPayload.summary(body, identifier: action_name == 'show')
  end
end
