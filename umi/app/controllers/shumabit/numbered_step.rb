# frozen_string_literal: true

# Shared handling of a numbered endpoint call. Each call carries `selection: { source_message_id, option }`, and the
# outer `source_message_id` must name the same approval note. A refusal after admission is a 422 `held` with a fixed
# reason; nothing is written.
module Umi::Shumabit::NumberedStep
  extend ActiveSupport::Concern

  OPTION = /\A[1-6]\z/

  included do
    rescue_from Umi::Shumabit::Selection::Held, with: :render_selection_held
    rescue_from(Umi::Shumabit::Selection::Done) { |done| render_done(done.result) }
  end

  private

  def numbered?
    params.key?(:selection)
  end

  def bridge_identity?
    Umi::Shumabit::SelectionConfiguration.bridge_user?(Current.user) &&
      Current.account.id == Umi::Shumabit::SelectionConfiguration.commerce_account_id
  end

  # The option number, once the nested selection names the outer approval. Raises ArgumentError otherwise.
  def selection_option
    selection = params.require(:selection)
    raise ArgumentError, 'Numbered selection is malformed' unless selection.respond_to?(:key?)

    outer = params.require(:source_message_id).to_s
    option = selection[:option]
    raise ArgumentError, 'Numbered selection names another approval' unless selection[:source_message_id].to_s == outer
    raise ArgumentError, 'Numbered option is malformed' unless option.is_a?(Integer) ? option.between?(1, 6) : option.to_s.match?(OPTION)

    option.to_i
  end

  def numbered_selection
    @numbered_selection ||= Umi::Shumabit::Selection.new(@conversation, params.require(:source_message_id))
  end

  def render_done(result)
    render json: { status: 'done', result: result }
  end

  def render_selection_held(error)
    render json: { status: 'held', reason: error.reason, text: error.message }, status: :unprocessable_entity
  end
end
