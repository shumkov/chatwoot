# frozen_string_literal: true

# Settings for numbered actions approved from a signed-in note. Every setting defaults to off, and a malformed list
# admits nothing, so a typo fails closed instead of widening the feature.
#
# - UMI_BRIDGE_PUBLIC_SEND_GUARD (`true` to enable): the bridge user cannot send public messages natively.
# - UMI_SHUMABIT_SELECTION_INBOX_IDS: inboxes where approvals bind and steps can be claimed. Treated as empty while
#   the guard is off.
# - UMI_SHUMABIT_REPLY_INBOX_IDS: inboxes where the drafted reply can be sent; only effective inside the selection list.
# - UMI_SHUMABIT_SELECTION_CONVERSATION_IDS: optional canary list of conversation display ids; unset or empty admits
#   every conversation of a listed inbox.
module Umi::Shumabit::SelectionConfiguration
  LIST = /\A[1-9]\d*\z/

  module_function

  def guard?
    ActiveModel::Type::Boolean.new.cast(ENV.fetch('UMI_BRIDGE_PUBLIC_SEND_GUARD', 'false')) == true
  end

  def bridge_user_id
    Umi::ShumabitReply::Configuration.bridge_user_id
  end

  def bridge_user?(user)
    user.is_a?(User) && bridge_user_id.present? && user.id == bridge_user_id
  end

  def commerce_account_id
    ENV.fetch('UMI_COMMERCE_ACCOUNT_ID', '1').to_i
  end

  def selection_inbox_ids
    guard? ? ids('UMI_SHUMABIT_SELECTION_INBOX_IDS') || [] : []
  end

  def reply_inbox_ids
    ids('UMI_SHUMABIT_REPLY_INBOX_IDS').to_a & selection_inbox_ids
  end

  # The server gate: approvals bind, and steps are claimed and written, only here.
  def server_gate?(conversation)
    conversation.account_id == commerce_account_id && selection_inbox_ids.include?(conversation.inbox_id) &&
      canary?(conversation)
  end

  def canary?(conversation)
    value = ENV.fetch('UMI_SHUMABIT_SELECTION_CONVERSATION_IDS', '')
    value.strip.empty? || ids('UMI_SHUMABIT_SELECTION_CONVERSATION_IDS').to_a.include?(conversation.display_id)
  end

  # Numbered email replies are not offered, even when the inbox is listed.
  def reply_inbox?(inbox)
    reply_inbox_ids.include?(inbox.id) && !inbox.channel.is_a?(Channel::Email)
  end

  # The inboxes that serve staff commerce commands.
  def commerce_inbox?(inbox_id)
    inbox_id == ENV.fetch('UMI_COMMERCE_META_INBOX_ID', '2').to_i || Umi::Shopify::CommerceCloudInboxes.include?(inbox_id)
  end

  # nil when unset or empty; [] when malformed, so it admits nothing.
  def ids(name)
    value = ENV.fetch(name, '')
    return if value.strip.empty?

    values = value.split(',', -1).map(&:strip)
    values.all?(LIST) ? values.map(&:to_i) : []
  end
end
