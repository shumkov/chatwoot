# frozen_string_literal: true

# The Meta commerce catalog linked to each WhatsApp Cloud inbox, from UMI_WHATSAPP_CATALOG_IDS: comma-separated
# "<inbox_id>:<catalog_id>" pairs such as "10:987654321098765,3:123456789012345". It is read on every call, so a changed
# environment applies without a restart. Absent or empty means no inbox has a catalog. Any malformed pair or a repeated
# inbox id disables every catalog, so a typo fails closed to website link cards instead of naming the wrong catalog.
module Umi::Shopify::WhatsappCatalogs
  PAIR = /\A([1-9]\d*)\s*:\s*([1-9]\d*)\z/

  def self.catalog_id_for(inbox_id)
    mapping[inbox_id.to_i]
  end

  def self.mapping
    pairs = ENV.fetch('UMI_WHATSAPP_CATALOG_IDS', '').split(',', -1).map { |segment| segment.strip.match(PAIR)&.captures }
    return pairs.to_h.transform_keys(&:to_i) if pairs.all? && pairs.map(&:first).uniq.length == pairs.length

    Rails.logger.warn('[UMI] UMI_WHATSAPP_CATALOG_IDS is malformed; no WhatsApp catalog is configured')
    {}
  end
end
