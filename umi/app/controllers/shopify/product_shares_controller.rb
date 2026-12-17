# frozen_string_literal: true

class Umi::Shopify::ProductSharesController < Api::V1::Accounts::Conversations::BaseController
  include Umi::Shumabit::NumberedStep

  NUMBERED_KINDS = %w[send-product].freeze
  NUMBERED_KEYS = %w[source_message_id selection facts items mode].freeze
  NUMBERED_FACTS = %w[product_id title variant_id variant_title image_url canonical_url].freeze
  NUMBERED_ITEM_FIELDS = %w[product_id title variant_id variant_title canonical_url].freeze

  # The numbered key check reads the JSON body as sent; a Rails wrapper copy would hide a caller's own wrapper key.
  wrap_parameters false

  before_action :bridge_context
  rescue_from ArgumentError, with: :invalid_command

  def show
    return numbered_show if numbered?

    render json: receipt(existing_message)
  end

  def create
    return numbered_create if numbered?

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

  # A numbered share is resolved and verified by Chatwoot from its own Shopify read, and answers the persisted card
  # message, never its later delivery state. A done step answers its recorded result, even with the gates off.
  def numbered_create
    option = selection_option
    done = numbered_selection.done_result(option, NUMBERED_KINDS)
    return render_done(done) if done
    return head :forbidden unless product_inbox?

    numbered_payload!
    numbered_selection.with_claimed_step(option, NUMBERED_KINDS) do |step|
      @message = numbered_card(step)
      numbered_selection.complete!(option, 'message_ids' => [@message.id])
    end
    render json: { status: 'created', message_id: @message.id }
  end

  def numbered_show
    option = selection_option
    done = numbered_selection.done_result(option, NUMBERED_KINDS)
    return render_done(done) if done
    return head :forbidden unless product_inbox?

    numbered_selection.with_claimed_step(option, NUMBERED_KINDS) { render json: receipt(existing_message) }
  end

  def numbered_card(step)
    @source.with_lock do
      share = share_params
      payload = share[:items] ? { 'items' => share[:items] } : share[:facts].merge('mode' => share[:mode])
      requester = Umi::Shopify::ProductSource.verify!(@source, payload, content: step.command)
      Umi::Shopify::NumberedProductFacts.new(shopify_hook).verify!(step.command, share)
      selection = { 'source_id' => @source.id, 'option' => step.option, 'draft_note_id' => step.draft_note_id, 'command_sha256' => step.sha256 }
      message = Umi::Shopify::ProductCardService.new(conversation: @conversation, **share, source_id: @source.id, requested_by: requester,
                                                     sender: Current.user, selection: selection).perform
      @source.update!(content_attributes: @source.content_attributes.merge('umi_product_share_message_id' => message.id))
      message
    end
  end

  # The raw request body is checked before permit, which would silently drop an unknown key. A numbered share carries no
  # query parameters, no wrapper key, never a price or a local snapshot time.
  def numbered_payload!
    valid = request.query_parameters.empty? && numbered_payload_valid?(request.request_parameters)
    Umi::Shumabit::Selection.held!(:payload_invalid) unless valid
  end

  def numbered_payload_valid?(input) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    facts = input['facts']
    items = input['items']
    (input.keys - NUMBERED_KEYS).empty? && input['selection'].is_a?(Hash) && input['selection'].keys.sort == %w[option source_message_id] &&
      (facts.nil? || (facts.is_a?(Hash) && (facts.keys - NUMBERED_FACTS).empty?)) &&
      (items.nil? || (items.is_a?(Array) && items.all? { |item| item.is_a?(Hash) && (item.keys - NUMBERED_ITEM_FIELDS).empty? }))
  end

  def shopify_hook
    Integrations::Hook.where(account_id: Current.account.id, app_id: 'shopify', status: :enabled).sole
  end

  # One product (`facts`, with an optional `mode: 'link'`) or a catalog selection (`items`), never both.
  def share_params
    raise ArgumentError, 'Send either product facts or catalog items' if params.key?(:facts) == params.key?(:items)
    raise ArgumentError, 'Unknown product share mode' unless params[:mode].nil? || (params[:mode] == 'link' && params.key?(:facts))
    return { items: catalog_items_param } if params.key?(:items)

    facts = params.require(:facts).permit(:product_id, :title, :variant_id, :variant_title, :image_url, :canonical_url,
                                          :snapshot_at, price: %i[amount currency market]).to_h
    { facts: facts, mode: params[:mode] }
  end

  # A numbered call is admitted to its inbox only after a done step has answered, so its readback works with the gates
  # off.
  def bridge_context
    return head :forbidden unless Current.user.is_a?(User) && Current.user.id.to_s == ENV['UMI_COMMERCE_BRIDGE_USER_ID'] &&
                                  Current.account.id == ENV.fetch('UMI_COMMERCE_ACCOUNT_ID', '1').to_i &&
                                  (numbered? || product_inbox?)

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
