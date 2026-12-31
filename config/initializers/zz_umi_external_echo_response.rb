# frozen_string_literal: true

Rails.application.reloader.to_prepare do
  installed = Message < Umi::ExternalEchoResponse
  native_response = Message.instance_method(:human_response?)
  native_response = native_response.super_method if installed
  unless Message.private_instance_methods(false).include?(:human_response?) && native_response&.parameters == []
    raise 'UMI external echo: native human response classification changed'
  end

  Message.prepend(Umi::ExternalEchoResponse) unless installed
end
