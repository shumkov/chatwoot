# frozen_string_literal: true

# UMI patch: website visitors never receive contact details.
# Rationale in umi/app/services/visitor_contact_payload.rb. Fail loud if
# upstream moves the broadcast step, since live updates would silently skip the filter.
Rails.application.config.to_prepare do
  unless ActionCableBroadcastJob.private_instance_methods(false).include?(:broadcast_to_members)
    raise 'UMI visitor contact payload: live update broadcast step changed'
  end

  ActionCableBroadcastJob.prepend(Umi::VisitorContactBroadcast) unless ActionCableBroadcastJob.include?(Umi::VisitorContactBroadcast)

  widget = Api::V1::Widget::BaseController
  widget.include(Umi::VisitorContactBoundary) unless widget.include?(Umi::VisitorContactBoundary)
end
