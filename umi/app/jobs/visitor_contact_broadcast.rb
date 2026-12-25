# frozen_string_literal: true

# UMI patch: live updates reach customers on their contact inbox stream. Filter
# them here, at the last step, because the job reloads the conversation for
# update events and would undo any filtering done when it was enqueued.
#
# Every customer stream loses the managed customer facts, as in
# Umi::Funnel::CustomerBroadcast. Only website visitors also lose the contact's
# details: public API clients receive those from their own inbox by contract.
module Umi::VisitorContactBroadcast
  private

  def broadcast_to_members(members, event_name, broadcast_data)
    streams = ContactInbox.joins(:inbox).where(pubsub_token: members).pluck(:pubsub_token, 'inboxes.channel_type')
    super(members - streams.map(&:first), event_name, broadcast_data)
    return if streams.empty?

    customer_data = Umi::Funnel::CustomerPayload.filter(broadcast_data)
    visitors, others = streams.partition { |_, channel_type| channel_type == 'Channel::WebWidget' }.map { |group| group.map(&:first) }
    super(others, event_name, customer_data)
    super(visitors, event_name, Umi::VisitorContactPayload.filter(customer_data)) if visitors.any?
  end
end
