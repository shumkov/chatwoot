# frozen_string_literal: true

# The WhatsApp Cloud inboxes that serve staff commerce commands and product shares.
#
# UMI_COMMERCE_CLOUD_INBOX_IDS, a comma-separated list of positive integers such as "3,10", wins whenever it
# is present. A present list that is empty or holds anything else admits no inbox, so a typo fails closed
# instead of falling back. Without the list, the single UMI_COMMERCE_CLOUD_INBOX_ID (default 3) applies.
module Umi::Shopify::CommerceCloudInboxes
  def self.include?(inbox_id)
    ids.include?(inbox_id)
  end

  def self.ids
    list = ENV.fetch('UMI_COMMERCE_CLOUD_INBOX_IDS', nil)
    return [ENV.fetch('UMI_COMMERCE_CLOUD_INBOX_ID', '3').to_i] if list.nil?

    values = list.split(',', -1).map(&:strip)
    values.all?(/\A[1-9]\d*\z/) ? values.map(&:to_i) : []
  end
end
