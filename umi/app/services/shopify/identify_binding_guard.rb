# frozen_string_literal: true

# UMI patch: a contact that carries a Shopify customer keeps that customer, its
# email and its phone when website visitors or public inbox API clients identify
# themselves. The details they send are unverified. They may lead to a linked
# contact, but do not merge it into another contact, replace its details or fill
# blank ones: other channels find contacts by email and phone.
#
# Staff and the Shopify sync link contacts at any time, so each decision reads
# the contacts under their row locks, taken in id order like
# Umi::Funnel::CustomerMerge. Staff merges call ContactMergeAction directly and
# are not affected.
module Umi::Shopify::IdentifyBindingGuard
  private

  def merge_contacts?(existing_contact, key)
    return super if existing_contact.blank? || existing_contact.id == @contact.id

    Contact.where(id: [existing_contact.id, @contact.id]).order(:id).lock.load
    [existing_contact, @contact].each(&:reload)
    return super unless shopify_linked?(@contact)

    @attributes_to_update.delete(key)
    false
  end

  # ContactMergeAction fills the base's blank fields from the merged contact. Its
  # row is deleted by the merge, so clearing it here only drops the inheritance.
  def merge_contact(base_contact, merge_contact)
    if base_contact.id != merge_contact.id && shopify_linked?(base_contact)
      merge_contact.update_columns(email: nil, phone_number: nil) # rubocop:disable Rails/SkipsModelValidations
    end
    super
  end

  def update_contact
    @contact.with_lock do
      @attributes_to_update -= %i[email phone_number] if shopify_linked?(@contact)
      super
    end
  end

  def shopify_linked?(contact)
    contact.additional_attributes['shopify_customer_id'].present?
  end
end
