# frozen_string_literal: true

# Lets Conversation#can_reply? (the reply composer, CSAT and auto-resolve) honour the same verified Meta ad-origin
# window that Umi::Funnel::MessageWindow exports, so the CRM producers and the native UI never disagree.
Rails.application.reloader.to_prepare do
  service = Conversations::MessageWindowService
  unless service.method_defined?(:can_reply?) && service.private_method_defined?(:messaging_window)
    raise 'UMI zz_umi_meta_ad_origin_window: Conversations::MessageWindowService#can_reply?/messaging_window changed — rebase the patch.'
  end

  # Messenger capture reads the clock through `try`, so a renamed parser method would silently store nothing.
  unless Integrations::Facebook::MessageParser.method_defined?(:time_stamp)
    raise 'UMI zz_umi_meta_ad_origin_window: Integrations::Facebook::MessageParser#time_stamp no longer exists — rebase the patch.'
  end

  # A malformed allowlist must stop boot rather than surface later as a reply-gate error.
  Umi::Funnel::MetaAdOriginWindow.verified_channels

  service.prepend(Umi::Funnel::MetaAdOriginWindow::ReplyWindow) unless service.include?(Umi::Funnel::MetaAdOriginWindow::ReplyWindow)
end
