# frozen_string_literal: true

class Umi::Shumabit::AskSendsController < Api::V1::Accounts::BaseController
  GO_REF = /\Aask:[A-Za-z0-9_-]{1,128}(?::[1-9][0-9]{0,19})?\z/
  SIGNATURE = /\Av1,([0-9]{1,12}),([a-f0-9]{64})\z/

  before_action :require_ask_signature
  skip_after_action :update_session_activity

  def index
    since = params[:since]
    return head :bad_request unless since.is_a?(String)

    start = [Time.iso8601(since), 48.hours.ago].max
    rows = ledger.where(state: 'sent', sent_at: start..Time.current).order(:sent_at, :id).to_a
    messages = Message.where(id: rows.map(&:message_id)).pluck(:id, :content_attributes).to_h
    render json: { sends: rows.map { |row| row.reconciliation_receipt(messages[row.message_id]) } }
  rescue ArgumentError
    head :bad_request
  end

  def show
    return head :bad_request unless GO_REF.match?(params[:go_ref])

    row = ledger.find_by(go_ref: params[:go_ref])
    return head :not_found unless row

    render json: row.receipt
  end

  def create
    payload = JSON.parse(request.raw_post.to_s)
    return head :bad_request unless payload.is_a?(Hash) && valid_reference?(payload)

    receipt = Umi::Shumabit::SubmitAskSend.new(account: Current.account, sender: current_user, payload: payload).perform
    render_receipt(receipt)
  rescue JSON::ParserError
    head :bad_request
  end

  def fence
    return head :bad_request unless GO_REF.match?(params[:go_ref])

    row = Current.account.with_lock('FOR NO KEY UPDATE') do
      ledger.find_or_create_by!(go_ref: params[:go_ref]) { |record| record.state = 'fenced' }
    end
    render json: row.receipt
  end

  private

  def validate_token_api_access
    Umi::Shumabit::AskSendPolicy.read_only_config { super }
  end

  def ledger
    Umi::AskSend.where(account_id: Current.account.id)
  end

  def require_ask_signature
    user = current_user
    head :forbidden unless Current.account.id == 1 && user.is_a?(User) && user.id == 9 && signed_request?
  end

  def signed_request?
    key = ENV.fetch('UMI_SHUMABIT_ASK_SEND_HMAC_KEY', '')
    match = SIGNATURE.match(request.headers['X-UMI-Ask-Send'])
    return false if key.blank? || !match

    timestamp, signature = match.captures
    return false if (Time.current.to_i - timestamp.to_i).abs > 60

    expected = OpenSSL::HMAC.hexdigest('SHA256', key, signed_fields(timestamp))
    ActiveSupport::SecurityUtils.secure_compare(expected, signature)
  end

  def signed_fields(timestamp)
    hash = Digest::SHA256.hexdigest(request.raw_post.to_s)
    ['v1', request.request_method, request.path, Current.account.id, timestamp, hash].join(',')
  end

  def valid_reference?(payload)
    ref = payload['go_ref']
    return true if ref.nil? && payload['dry_run'] == true

    ref.is_a?(String) && GO_REF.match?(ref)
  end

  def render_receipt(receipt)
    status = %w[refused fenced].include?(receipt.fetch(:state)) ? :unprocessable_entity : :ok
    render json: receipt, status: status
  end
end
