# frozen_string_literal: true

# Control calls of a numbered approval run, for the bridge user only. They take `source_message_id` (and `option` to
# claim) directly, with no nested selection.
#
# - GET returns the claim record as stored (JSON null before any claim), with no gate or freshness check.
# - POST `action: claim` claims one option after every check passes under the locks, and returns what to run.
# - POST `action: close` closes the run, idempotently; it works with the gates off and after a deletion.
# A missing approval note answers 404 `not_claimable`; one with neither a record nor a valid binding answers 409.
class Umi::Shumabit::SelectionStepsController < Api::V1::Accounts::Conversations::BaseController
  include Umi::Shumabit::NumberedStep

  before_action :bridge_only
  rescue_from Umi::Shumabit::Selection::NotClaimable, with: :render_not_claimable
  rescue_from ArgumentError, with: :render_rejected

  def show
    render json: selection.readback
  end

  def create
    case request.request_parameters['action']
    when 'claim' then render json: selection.claim!(claim_option)
    when 'close' then render json: selection.close!
    else raise ArgumentError, 'Unknown selection action'
    end
  end

  private

  def bridge_only
    head :forbidden unless bridge_identity?
  end

  def selection
    @selection ||= Umi::Shumabit::Selection.new(@conversation, params.require(:source_message_id))
  end

  def claim_option
    option = request.request_parameters['option']
    raise ArgumentError, 'Numbered option is malformed' unless option.is_a?(Integer) && option.between?(1, 6)

    option
  end

  def render_not_claimable(error)
    render json: { status: 'not_claimable' }, status: error.status
  end

  def render_rejected(error)
    render json: { status: 'rejected', text: error.message }, status: :unprocessable_entity
  end
end
