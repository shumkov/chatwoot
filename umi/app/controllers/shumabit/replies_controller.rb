# frozen_string_literal: true

# Sends the reply a signed-in staff member approved by number, as that staff member. The bridge user may only ask:
# the text must equal the approved draft's reply and its hash, and the step must be claimed and fresh. A done step
# answers its recorded result before any inbox check, so it reads back with the gates off.
#
# Admission is 403: another user or account, an inbox outside UMI_SHUMABIT_REPLY_INBOX_IDS (or outside the selection
# gate), or an email inbox. Every other refusal is a 422 `held` with a fixed reason, and creates nothing.
class Umi::Shumabit::RepliesController < Api::V1::Accounts::Conversations::BaseController
  include Umi::Shumabit::NumberedStep

  KINDS = %w[reply].freeze

  before_action :bridge_only
  rescue_from ArgumentError, with: :render_rejected

  def show
    option = selection_option
    done = numbered_selection.done_result(option, KINDS)
    return render_done(done) if done
    return head :forbidden unless reply_inbox?

    numbered_selection.with_claimed_step(option, KINDS) { render json: { status: 'claimed' } }
  end

  def create
    option = selection_option
    done = numbered_selection.done_result(option, KINDS)
    return render_done(done) if done
    return head :forbidden unless reply_inbox?

    message = Umi::Shumabit::NumberedReply.new(@conversation, numbered_selection).perform(option, params.require(:content).to_s,
                                                                                          params.require(:sha256).to_s)
    render json: { status: 'created', message_id: message.id, text: 'Reply created.' }
  end

  private

  def bridge_only
    head :forbidden unless bridge_identity?
  end

  def reply_inbox?
    Umi::Shumabit::SelectionConfiguration.reply_inbox?(@conversation.inbox)
  end

  def render_rejected(error)
    render json: { status: 'rejected', text: error.message }, status: :unprocessable_entity
  end
end
