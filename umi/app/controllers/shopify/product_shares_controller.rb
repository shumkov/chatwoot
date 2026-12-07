# frozen_string_literal: true

class Umi::Shopify::ProductSharesController < Api::V1::Accounts::Conversations::BaseController
  before_action :bridge_context
  rescue_from ArgumentError, with: :invalid_command

  def show
    render json: receipt(existing_message)
  end

  def create
    @source.with_lock do
      share = share_params
      payload = share[:items] ? { 'items' => share[:items] } : share[:facts].merge('mode' => share[:mode])
      requester = Umi::Shopify::ProductSource.verify!(@source, payload)
      @message = existing_message || Umi::Shopify::ProductCardService.new(conversation: @conversation, **share,
                                                                          source_id: @source.id, requested_by: requester,
                                                                          sender: Current.user).perform
      @source.update!(content_attributes: @source.content_attributes.merge('umi_product_share_message_id' => @message.id))
    end
    render json: receipt(@message)
  end

  private

  # One product (`facts`, with an optional `mode: 'link'`) or a catalog selection (`items`), never both.
  def share_params
    raise ArgumentError, 'Send either product facts or catalog items' if params.key?(:facts) == params.key?(:items)
    raise ArgumentError, 'Unknown product share mode' unless params[:mode].nil? || (params[:mode] == 'link' && params.key?(:facts))
    return { items: catalog_items_param } if params.key?(:items)

    facts = params.require(:facts).permit(:product_id, :title, :variant_id, :variant_title, :image_url, :canonical_url,
                                          :snapshot_at, price: %i[amount currency market]).to_h
    { facts: facts, mode: params[:mode] }
  end

  def bridge_context
    return head :forbidden unless Current.user.is_a?(User) && Current.user.id.to_s == ENV['UMI_COMMERCE_BRIDGE_USER_ID'] &&
                                  Current.account.id == ENV.fetch('UMI_COMMERCE_ACCOUNT_ID', '1').to_i &&
                                  product_inbox?

    @source = @conversation.messages.find(params.require(:source_message_id))
  end

  def product_inbox?
    channel = @conversation.inbox.channel
    return @conversation.inbox_id == ENV.fetch('UMI_COMMERCE_META_INBOX_ID', '2').to_i if channel.is_a?(Channel::FacebookPage)

    channel.is_a?(Channel::Whatsapp) && channel.provider == 'whatsapp_cloud' &&
      Umi::Shopify::CommerceCloudInboxes.include?(@conversation.inbox_id)
  end

  def catalog_items_param
    items = params.slice(:items).permit(items: Umi::Shopify::ProductCardService::ITEM_FIELDS)[:items]
    raise ArgumentError, 'A catalog selection needs 2 to 30 products' unless items.is_a?(Array) && items.length.between?(2, 30)

    items.map(&:to_h)
  end

  def existing_message
    id = @source.content_attributes['umi_product_share_message_id']
    @conversation.messages.find(id) if id
  end

  def receipt(message)
    state = message&.content_attributes&.dig('umi_product_delivery', 'state') || (message ? 'queued' : 'not_found')
    state = message.source_id.present? ? 'accepted' : 'ambiguous' if state == 'dispatching'
    { status: state, message_id: message&.id, text: "Product share #{state}." }
  end

  def invalid_command(error)
    render json: { status: 'rejected', text: error.message }, status: :unprocessable_entity
  end
end
