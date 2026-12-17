# frozen_string_literal: true

module Umi::Shopify::ProductRetry
  include Umi::Conversations::SignedInSession

  def retry
    @message ||= @conversation.messages.find_by(id: permitted_params[:id])
    return super unless @message&.content_attributes&.key?('umi_product_card')

    retry_product_share
  end

  private

  # A rejected card is sent again only by a person from a signed-in session, never by the shared access token.
  def retry_product_share
    return render json: { error: 'Retry a product card from your own signed-in Chatwoot session.' }, status: :forbidden unless signed_in_retry?

    message.with_lock do
      state = message.content_attributes.dig('umi_product_delivery', 'state')
      next render json: { error: 'Reconcile the product share before retry.' }, status: :conflict unless state == 'rejected'

      verify_product_requester!
      message.update!(content_attributes: message.content_attributes.except('umi_product_delivery'))
      Messages::StatusUpdateService.new(message, 'sent').perform
      SendReplyJob.perform_later(message.id)
    end
    head :accepted unless performed?
  rescue ArgumentError, ActiveRecord::RecordNotFound => e
    render json: { error: e.message }, status: :conflict
  end

  def signed_in_retry?
    user, client = signed_in_session_candidate
    user.present? && signed_in_session?(user, client)
  end

  def verify_product_requester!
    card = message.content_attributes.fetch('umi_product_card')
    source = @conversation.messages.find(card.fetch('source_id'))
    content = card.key?('selection') ? Umi::Shumabit::Selection.bound_command!(source, card['selection'], card_id: message.id) : source.content
    requester = Umi::Shopify::ProductSource.verify!(source, card, content: content)
    raise ArgumentError, 'Staff requester changed.' unless requester == card['requested_by']

    Umi::Shopify::ProductSource.bound_share!(source, message)
  end
end
