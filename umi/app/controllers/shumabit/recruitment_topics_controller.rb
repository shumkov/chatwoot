# frozen_string_literal: true

class Umi::Shumabit::RecruitmentTopicsController < Api::V1::Accounts::Conversations::BaseController
  LABEL = 'recruitment'
  POSITIVE_ID = /\A[1-9]\d*\z/
  CUSTOMER_LABELS = (Umi::Funnel::Configuration::CUSTOMER_LABELS +
    %w[lead-qualified lead-converted spam collaboration_request collaboration-pending]).freeze
  CUSTOMER_STATUSES = %w[qualified order_placed purchased].freeze

  def create
    source_message_id = params.require(:source_message_id).to_s
    return head :unprocessable_entity unless source_message_id.match?(POSITIVE_ID)

    # with_lock reloads the conversation as it acquires the row lock.
    reason = @conversation.with_lock do
      refusal = refusal_reason(source_message_id.to_i)
      next refusal if refusal

      @conversation.add_labels([LABEL]) if @conversation.label_list.exclude?(LABEL)
      nil
    end
    return render json: { status: 'refused', reason: reason }, status: :conflict if reason

    render json: { status: 'labelled' }
  end

  private

  def current_account
    configuration = Umi::Shumabit::SelectionConfiguration
    return head :forbidden unless configuration.bridge_user?(Current.user) && params[:account_id] == configuration.commerce_account_id.to_s

    super
  end

  def render_authenticate_error
    head :forbidden
  end

  def render_unauthorized(_message)
    head :forbidden
  end

  def refusal_reason(source_message_id)
    return 'inbox' unless allowed_inbox?
    return 'closed' if @conversation.resolved? || @conversation.contact.additional_attributes['umi_profile_redacted']
    return 'source' unless source_message_id == latest_customer_message_id
    return 'removed_by_operator' if Umi::Funnel::TopicCorrection.state(@conversation)[:removals].key?(LABEL)
    return 'customer' if customer_conversation?

    nil
  end

  def allowed_inbox?
    ids = ENV.fetch('UMI_SHUMABIT_RECRUITMENT_INBOX_IDS', '').split(',', -1)
    ids.all?(POSITIVE_ID) && ids.include?(@conversation.inbox_id.to_s)
  end

  def latest_customer_message_id
    messages = Umi::Funnel::ClassificationContext.public_messages(@conversation)
    messages.incoming.where(sender_type: 'Contact').reorder(created_at: :desc, id: :desc).pick(:id)
  end

  def customer_conversation?
    labels = @conversation.label_list
    labels.intersect?(CUSTOMER_LABELS) || labels.any? { |label| label.start_with?('intent-', 'support-') } ||
      CUSTOMER_STATUSES.include?(@conversation.custom_attributes['umi_sales_status'])
  end
end
