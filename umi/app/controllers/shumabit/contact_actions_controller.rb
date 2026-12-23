# frozen_string_literal: true

class Umi::Shumabit::ContactActionsController < Api::V1::Accounts::Conversations::BaseController
  include Umi::Shumabit::NumberedStep

  wrap_parameters false
  before_action :bridge_only
  rescue_from ArgumentError, with: :render_invalid_payload

  def show
    option = selection_option
    done = numbered_selection.done_result(option, [kind])
    return render_done(done) if done

    numbered_selection.with_claimed_step(option, [kind]) { render json: { status: 'claimed' } }
  end

  def create
    validate_payload!
    option = selection_option
    result = numbered_selection.done_result(option, [kind])
    return render_done(result) if result

    numbered_selection.with_claimed_step(option, [kind]) do |step, contact|
      result = perform!(step, contact)
      numbered_selection.complete!(option, result)
    end
    render_done(result)
  end

  private

  def bridge_only
    head :forbidden unless bridge_identity?
  end

  def kind
    request.path_parameters.fetch(:kind)
  end

  def validate_payload!
    input = request.request_parameters
    selection = input['selection']
    return if request.query_parameters.empty? && input.keys.sort == %w[selection source_message_id] &&
              selection.is_a?(Hash) && selection.keys.sort == %w[option source_message_id]

    Umi::Shumabit::Selection.held!(:payload_invalid)
  end

  def render_invalid_payload
    render_selection_held(Umi::Shumabit::Selection::Held.new(:payload_invalid))
  end

  def perform!(step, contact)
    if step.kind == 'contact-save'
      Umi::Shumabit::ContactSave.perform!(contact, Umi::Shumabit::ContactSave.parse(step.command))
      { 'contact_id' => contact.id }
    else
      customer_id = step.command.delete_prefix('/customer-link ')
      Umi::Shopify::ManualLinkService.link_customer_once(contact, customer_id)
      { 'shopify_customer_id' => customer_id }
    end
  rescue Umi::Shopify::CommerceError => e
    Umi::Shumabit::Selection.held!(e.message)
  end
end
