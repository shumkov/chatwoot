# frozen_string_literal: true

# UMI patch: numbered actions approved from a signed-in note of bare option numbers (`1`, `1+2`). Reserved content_attributes keys
# are writable only by the numbered-action services, an approval binds its target when it is created, and the bridge
# user claims, closes and runs steps through these endpoints. Every setting defaults to off. Rationale:
# umi/app/services/shumabit/selection.rb and umi/app/models/selection_reserved_attributes.rb.
#
# Fail loud if upstream moves anything this relies on: a silently missing hook would let a client plant a binding or a
# claim record, or bind an approval to the wrong note.
Rails.application.routes.append do
  scope '/api/v1/accounts/:account_id/umi/shumabit/conversations/:conversation_id' do
    get '/selection_steps', to: 'umi/shumabit/selection_steps#show'
    post '/selection_steps', to: 'umi/shumabit/selection_steps#create'
    get '/replies', to: 'umi/shumabit/replies#show'
    post '/replies', to: 'umi/shumabit/replies#create'
    get '/contact_saves', to: 'umi/shumabit/contact_actions#show', defaults: { kind: 'contact-save' }
    post '/contact_saves', to: 'umi/shumabit/contact_actions#create', defaults: { kind: 'contact-save' }
    get '/customer_links', to: 'umi/shumabit/contact_actions#show', defaults: { kind: 'customer-link' }
    post '/customer_links', to: 'umi/shumabit/contact_actions#create', defaults: { kind: 'customer-link' }
    post '/recruitment_topic', to: 'umi/shumabit/recruitment_topics#create'
  end
end

Rails.application.config.to_prepare do
  raise 'UMI numbered actions: message attributes store changed' unless Message.stored_attributes.key?(:content_attributes)
  raise 'UMI numbered actions: in_reply_to resolution changed' unless Message.private_method_defined?(:ensure_in_reply_to)

  # The binding reads the signed-in provenance stamped in the same create, so provenance must run first.
  Message.include(Umi::SignedInNoteProvenance) unless Message.include?(Umi::SignedInNoteProvenance)
  Message.include(Umi::SelectionReservedAttributes) unless Message.include?(Umi::SelectionReservedAttributes)
end
