# frozen_string_literal: true

# UMI patch: payloads for a website visitor's browser identify the contact and
# carry none of its stored details (name, email, phone, identifier, attributes).
# The widget does not use them.
#
# Contacts appear in known places: `contact` in a response, `sender` of a
# message or of conversation meta, and `user` of a typing event. Staff in those
# places stay as they are. Free-form attributes are not contacts and are not
# searched.
module Umi::VisitorContactPayload
  CONTACT_KEYS = %w[id pubsub_token].freeze
  SENDER_KEYS = %w[id type].freeze
  SUMMARY_KEYS = %w[id has_email has_name has_phone_number widget_auth_token].freeze
  FREE_FORM = %w[content_attributes custom_attributes additional_attributes].freeze

  class << self
    def filter(value)
      case value
      when Hash then value.to_h { |key, entry| [key, filter_entry(key.to_s, entry)] }
      when Array then value.map { |entry| filter(entry) }
      else value
      end
    end

    # Body of the widget contact endpoint. The widget only asks whether there is
    # an identifier, so `show` answers that instead of the stored value.
    def summary(contact, identifier: false)
      result = contact.slice(*SUMMARY_KEYS)
      identifier ? result.merge('identifier' => contact['identifier'].present?) : result
    end

    private

    def filter_entry(key, entry)
      return entry if FREE_FORM.include?(key)
      return filter(entry) unless entry.is_a?(Hash)
      return only(entry, CONTACT_KEYS) if key == 'contact'
      return only(entry, SENDER_KEYS) if %w[sender user].include?(key) && (entry[:type] || entry['type']) == 'contact'

      filter(entry)
    end

    def only(contact, keys)
      contact.select { |key, _| keys.include?(key.to_s) }
    end
  end
end
