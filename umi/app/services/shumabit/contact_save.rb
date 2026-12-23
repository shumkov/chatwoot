# frozen_string_literal: true

module Umi::Shumabit::ContactSave
  COLUMNS = { 'name' => :name, 'email' => :email, 'phone' => :phone_number }.freeze
  FIELD = /\A(name|email|phone): ([^\x00\n]+)\z/

  module_function

  def parse(command)
    action, *lines = command.split("\n", -1)
    return unless action == '/contact-save' && lines.length.between?(1, COLUMNS.size)
    return if Umi::Shumabit::SelectionOptions.reserved_label?(command)

    fields = lines.filter_map { |line| parse_field(line) }.to_h
    fields if fields.size == lines.size
  end

  def parse_field(line)
    match = FIELD.match(line)
    return unless match

    field, value = match.captures
    value = value.downcase if field == 'email'
    [field, value] if valid_value?(field, value)
  end

  def valid_value?(field, value)
    return false if value.blank? || value != value.strip || value.length > ApplicationRecord::MAX_STRING_COLUMN_LENGTH

    case field
    when 'email' then Umi::Shopify::CustomerIdentity::EMAIL.match?(value)
    when 'phone' then Umi::Shopify::CustomerContactMapper::E164.match?(value)
    else true
    end
  end

  # The account and contact locks are held by Selection. Check all fields before changing any.
  def perform!(contact, fields)
    check_conflicts!(contact, fields)
    if Umi::Shopify::CustomerIdentity.identifier_in_use?(contact, email: fields['email'], phone: fields['phone'])
      Umi::Shumabit::Selection.held!(:identifier_in_use)
    end

    fields.each do |field, value|
      column = COLUMNS.fetch(field)
      contact[column] = value if contact[column].blank?
    end
    # The proposed fields are already validated. Contact validation could rewrite an existing email.
    contact.save!(validate: false) if contact.changed?
  rescue ActiveRecord::RecordNotUnique
    Umi::Shumabit::Selection.held!(:identifier_in_use)
  end

  def check_conflicts!(contact, fields)
    fields.each do |field, value|
      current = contact[COLUMNS.fetch(field)]
      current = current.downcase if field == 'email' && current
      Umi::Shumabit::Selection.held!("#{field}_conflict") if current.present? && current != value
    end
  end
end
