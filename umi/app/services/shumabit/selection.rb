# frozen_string_literal: true

# Runs the numbered steps a signed-in staff member approved with a bare-number note such as `1+2`. Chatwoot is the authority for
# every step: it admits the approval, uses the target bound when the approval was created, checks the target's
# options and their display, checks that nothing changed since the draft, claims the step in its own record and marks
# it done only from its own writes. Nothing a caller reports is trusted.
#
# Every claim and numbered write takes the same locks in the same order and reloads each record after locking it:
# the account, the contact, then the conversation (the order of other contact writers), the approval note and the
# target note. Close takes all but the target.
#
# The claim record lives on the approval note, as `umi_selection`:
#   { version: 1, draft_note_id:, source_sha256:, options: [1, 3], closed: false,
#     steps: { "1" => { state: "done", result: { message_ids: [813] } }, "3" => { state: "claimed" } } }
# `result` holds ids only. A close turns claimed steps into closed ones and refuses every later claim.
class Umi::Shumabit::Selection # rubocop:disable Metrics/ClassLength
  RECORD = 'umi_selection'
  SOURCE = 'umi_selection_source_id'
  BINDING = Umi::SelectionReservedAttributes::BINDING
  INVALID_REASONS = %w[no_target ambiguous_target stale_target customer_wrote].freeze
  BRIDGE_VERIFIED = Umi::Shumabit::SelectionOptions::KINDS - Umi::Shumabit::SelectionOptions::CHATWOOT_VERIFIED
  TEXTS = {
    'source_changed' => 'Held: the approval note changed or is no longer a signed-in staff approval.',
    'no_target' => "Held: there is no single current numbered draft. Use the latest draft's numbers, ask @shumabit for a new draft, " \
                   'or type the command.',
    'ambiguous_target' => 'Held: more than one numbered draft is open. Ask @shumabit for a new draft or type the command.',
    'stale_target' => 'Held: the numbered draft is out of date or already used. Ask @shumabit for a new draft or type the command.',
    'target_changed' => 'Held: the numbered draft changed or was deleted.',
    'superseded' => 'Held: a newer draft replaced this one.',
    'customer_wrote' => 'Held: the customer wrote after this draft. Wait for the new draft or act by hand.',
    'member_deleted' => 'Held: a message this draft answers was deleted or is not a customer message.',
    'conversation_changed' => 'Held: the conversation changed since this draft.',
    'inactive' => 'Held: numbered actions are not active here for this step.',
    'already_used' => 'Held: another approval already used this draft.',
    'invalid_selection' => 'Held: these option numbers cannot run together.',
    'closed' => 'Held: this approval run is closed.',
    'already_claimed' => 'Held: this option was already claimed.',
    'out_of_order' => 'Held: an earlier option of this approval is not done.',
    'not_claimed' => 'Held: this option is not claimed for this action.',
    'digest_mismatch' => 'Held: the text differs from the approved draft.',
    'text_check' => 'Held: the reply text cannot be sent as is.',
    'too_long' => 'Held: the reply is longer than this channel allows.',
    'window_closed' => 'Held: the messaging window is closed.',
    'payload_invalid' => 'Held: the request carries fields a numbered step does not allow.',
    'product_mismatch' => 'Held: the product facts differ from the current Shopify product.',
    'not_sellable_online' => 'Held: the product is not sellable online.',
    'shopify_unavailable' => 'Held: Shopify could not be read; nothing was sent.',
    'name_conflict' => 'Held: the contact already has a different name.',
    'email_conflict' => 'Held: the contact already has a different email.',
    'phone_conflict' => 'Held: the contact already has a different phone.',
    'identifier_in_use' => 'Held: another contact in this account already has one of these identifiers.',
    'redacted' => 'Held: the contact was redacted.',
    'already_linked' => 'Held: the contact already has a Shopify customer link.',
    'customer_bound_elsewhere' => 'Held: another contact already links to this Shopify customer.',
    'customer_unreadable' => 'Held: Shopify did not return the requested customer.',
    'no_identifier' => 'Held: the contact has no email or phone to verify.',
    's_missing_identifier' => 'Held: Shopify lacks an identifier needed to verify the contact.',
    'email_differs' => 'Held: the contact email differs from Shopify.',
    'phone_differs' => 'Held: the contact phone differs from Shopify.'
  }.freeze

  class Held < StandardError
    attr_reader :reason

    def initialize(reason)
      @reason = reason.to_s
      super(TEXTS.fetch(@reason))
    end
  end

  # The approval note is missing, or holds neither a record nor a valid binding: there is nothing to close or claim.
  class NotClaimable < StandardError
    attr_reader :status

    def initialize(status)
      @status = status
      super('not_claimable')
    end
  end

  # The step was done meanwhile: the caller answers its recorded result and writes nothing.
  class Done < StandardError
    attr_reader :result

    def initialize(result)
      @result = result
      super('done')
    end
  end

  Step = Data.define(:option, :kind, :command, :sha256, :draft_note_id, :reply)

  class << self
    def held!(reason)
      raise Held, reason
    end

    def valid_binding?(binding)
      binding.is_a?(Hash) && binding.keys.sort == %w[draft_note_id marker_sha256 note_sha256] &&
        Umi::Shumabit::SelectionOptions.id?(binding['draft_note_id']) &&
        [binding['note_sha256'], binding['marker_sha256']].all? { |sha| sha.is_a?(String) && sha.match?(Umi::Shumabit::SelectionOptions::SHA256) }
    end

    # The trusted bridge marker of a note, or nil.
    def marker(message)
      return unless message

      Umi::ShumabitReply::Evidence.marker(message, message.account_id, Umi::Shumabit::SelectionConfiguration.bridge_user_id,
                                          Umi::ShumabitReply::Configuration.bridge_author_intervals)
    end

    # Delivery and retry of a numbered product card prove provenance, not freshness: the approval is still a signed-in
    # staff approval naming the option, its record has that option done with this card in the result, and the bound
    # target still carries that command under the same hash. Returns the command the card must match.
    # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    def bound_command!(source, selection, card_id:)
      option = selection.is_a?(Hash) ? selection['option'] : nil
      unless selection.is_a?(Hash) && selection['source_id'] == source.id && admitted?(source) &&
             Umi::Shumabit::Approval.parse(source.content)&.options&.include?(option)
        raise ArgumentError, 'Numbered approval is no longer valid.'
      end

      binding = source.content_attributes[BINDING]
      step = source.content_attributes.dig(RECORD, 'steps', option.to_s)
      unless valid_binding?(binding) && binding['draft_note_id'] == selection['draft_note_id'] && step.is_a?(Hash) &&
             step['state'] == 'done' && Array(step.dig('result', 'message_ids')).include?(card_id)
        raise ArgumentError, 'Product card is not the one its numbered approval created.'
      end

      item = marker(source.conversation.messages.find_by(id: binding['draft_note_id']))&.dig('options', 'items', option - 1)
      unless item.is_a?(Hash) && item['kind'] == 'send-product' && item['sha256'] == selection['command_sha256'] &&
             item['command'].is_a?(String) && Umi::Shumabit::SelectionOptions.sha256(item['command']) == item['sha256']
        raise ArgumentError, 'Numbered draft no longer names this product command.'
      end

      item['command']
    end
    # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

    # A signed-in staff note: a private outgoing note by an account user other than the bridge user, not written
    # by the bridge and not deleted, carrying its sender's signed-in provenance.
    def admitted?(source)
      source.present? && Umi::Shopify::ProductSource.staff_source?(source) &&
        source.sender_id != Umi::Shumabit::SelectionConfiguration.bridge_user_id
    end

    def valid_request_source?(evidence, marker, target)
      return true unless marker['staff_initiated'] == true

      source = evidence.message(marker['source_message_id'])
      admitted?(source) && source.account_id == target.account_id && source.id < target.id && source.created_at.to_i <= target.created_at.to_i
    end
  end

  attr_reader :approval

  def initialize(conversation, source_message_id)
    @conversation = conversation
    @source_id = source_message_id.to_s.match?(Umi::SelectionReservedAttributes::NUMERIC_ID) ? source_message_id.to_i : nil
  end

  # The record as stored, with no gate or freshness check: the authoritative readback of steps and close.
  def readback
    approval = @source_id && @conversation.messages.find_by(id: @source_id)
    raise NotClaimable, :not_found unless approval

    approval.content_attributes[RECORD]
  end

  def claim!(option) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity
    locked do
      step = verify!(option)
      record = current_record || { 'version' => 1, 'draft_note_id' => step.draft_note_id, 'source_sha256' => source_sha256,
                                   'options' => @parsed.options.sort, 'closed' => false, 'steps' => {} }
      held!(:closed) if record['closed']
      held!(:already_claimed) if record['steps'].key?(option.to_s)
      held!(:out_of_order) unless record['options'].select { |number| number < option }.all? { |number| state(record, number) == 'done' }

      record = record.deep_dup
      record['steps'][option.to_s] = { 'state' => 'claimed' }
      write!(@approval, RECORD => record)
      write!(@target, SOURCE => @approval.id) unless @target.content_attributes[SOURCE]
      { kind: step.kind, command: step.command, sha256: step.sha256, draft_note_id: step.draft_note_id }
    end
  end

  # Idempotent, and independent of gates, freshness, provenance and the target, so a run can always be closed.
  def close!
    locked(target: false) do
      raise NotClaimable, :not_found unless @approval

      record = current_record
      if record
        record = closed_record(record) unless record['closed']
      elsif self.class.valid_binding?(@approval.content_attributes[BINDING])
        record = write!(@approval, RECORD => { 'closed' => true, 'steps' => {} })[RECORD]
      else
        raise NotClaimable, :conflict
      end
      record
    end
  end

  # A numbered write or claimed read: under the locks, the step is claimed, of one of these kinds, in an open run, and
  # every check passes again. The block runs inside the locks; call complete! from it to record the write. A step done
  # meanwhile raises Done with its recorded result.
  def with_claimed_step(option, kinds) # rubocop:disable Metrics/CyclomaticComplexity
    locked do
      held!(:source_changed) unless @approval
      record = current_record
      raise Done, done_result(option, kinds) if record && state(record, option) == 'done'

      held!(:not_claimed) unless record && !record['closed'] && state(record, option) == 'claimed'

      step = verify!(option)
      held!(:not_claimed) unless kinds.include?(step.kind)

      yield step, @contact
    end
  end

  def complete!(option, result)
    @approval.reload
    record = current_record.deep_dup
    record['steps'][option.to_s] = { 'state' => 'done', 'result' => result }
    write!(@approval, RECORD => record)
  end

  # The recorded result of a done step of one of these kinds, or nil when the step is not done. Reads no live state and
  # ignores the gates, but still checks the binding and the step's kind.
  def done_result(option, kinds) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    approval = @source_id && @conversation.messages.find_by(id: @source_id)
    step = approval&.content_attributes&.dig(RECORD, 'steps', option.to_s)
    return unless step.is_a?(Hash) && step['state'] == 'done'

    binding = approval.content_attributes[BINDING]
    bound = self.class.valid_binding?(binding) && approval.content_attributes.dig(RECORD, 'draft_note_id') == binding['draft_note_id']
    held!(:no_target) unless bound
    item = self.class.marker(@conversation.messages.find_by(id: binding['draft_note_id']))&.dig('options', 'items', option - 1)
    held!(:not_claimed) unless item.is_a?(Hash) && kinds.include?(item['kind'])

    step['result']
  end

  private

  def held!(reason)
    self.class.held!(reason)
  end

  def locked(target: true)
    @conversation.account.with_lock('FOR NO KEY UPDATE') do
      @contact = Contact.lock.find_by(id: @conversation.contact_id)
      @conversation = Conversation.lock.find(@conversation.id)
      @approval = @source_id && Message.lock.find_by(id: @source_id, conversation_id: @conversation.id)
      @target = (id = target && approval_binding&.fetch('draft_note_id')) && Message.lock.find_by(id: id, conversation_id: @conversation.id)
      yield
    end
  end

  # The binding's own reason when the approval was bound to nothing valid.
  def invalid_binding_reason
    reason = @approval.content_attributes[BINDING].then { |value| value['invalid'] if value.is_a?(Hash) }
    INVALID_REASONS.include?(reason) ? reason : 'no_target'
  end

  # The target's owner is set once and never replaced. While it is unset, only the earliest approval whose visible
  # valid binding names the target may take it; serial ids give that order even when inserts commit out of order.
  def owner?
    owner = @target.content_attributes[SOURCE]
    return owner == @approval.id if owner.present?

    @conversation.messages.where(private: true).where(id: ...@approval.id).pluck(:content_attributes).none? do |attributes|
      binding = attributes.to_h[BINDING]
      self.class.valid_binding?(binding) && binding['draft_note_id'] == @target.id
    end
  end

  def approval_binding
    value = @approval&.content_attributes&.[](BINDING)
    value if self.class.valid_binding?(value)
  end

  def current_record
    @approval.content_attributes[RECORD]
  end

  def state(record, number)
    record.dig('steps', number.to_s, 'state')
  end

  def source_sha256
    Umi::Shumabit::SelectionOptions.sha256(@approval.content.to_s)
  end

  def closed_record(record)
    record = record.deep_dup
    record['closed'] = true
    record['steps'].each_value { |step| step['state'] = 'closed' if step['state'] == 'claimed' }
    write!(@approval, RECORD => record)[RECORD]
  end

  # Reloads first: the caller may have written the same row meanwhile, and the locks are held. Only the reserved keys
  # change, so the write skips validations and callbacks: a busy conversation's flood check must not refuse a close.
  def write!(message, attributes)
    message.reload
    message.update_columns(content_attributes: message.content_attributes.merge(attributes)) # rubocop:disable Rails/SkipsModelValidations
    message.content_attributes
  end

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Metrics/MethodLength
  def verify!(option)
    held!(:conversation_changed) unless @contact && @conversation.contact_id == @contact.id
    held!(:source_changed) unless self.class.admitted?(@approval)
    @parsed = Umi::Shumabit::Approval.parse(@approval.content)
    held!(:source_changed) unless @parsed
    held!(:invalid_selection) unless @parsed.options.include?(option)
    record = current_record
    held!(:source_changed) if record&.key?('source_sha256') && record['source_sha256'] != source_sha256
    held!(invalid_binding_reason) unless approval_binding
    held!(:no_target) if record&.key?('draft_note_id') && record['draft_note_id'] != approval_binding['draft_note_id']
    held!(:no_target) unless @target.nil? || @target.id < @approval.id

    marker = target_marker
    @evidence = Umi::ShumabitReply::Evidence.read(@conversation, bridge_user_id: Umi::Shumabit::SelectionConfiguration.bridge_user_id,
                                                                 author_intervals: Umi::ShumabitReply::Configuration.bridge_author_intervals)
    held!(:superseded) if @evidence.trusted_notes.any? { |note| after?(note.message, @target) }
    membership!(marker)
    tail!(marker['options'], record)
    held!(:conversation_changed) if @conversation.contact_id != marker.dig('options', 'contact_id') ||
                                    Umi::ShumabitReply::Evidence.redacted?(@contact) || (@conversation.resolved? && marker['staff_initiated'] != true)

    items = marker.dig('options', 'items')
    held!(:invalid_selection) unless option.between?(1, items.length)
    item = items[option - 1]
    held!(:inactive) unless active?(item['kind'])
    held!(:already_used) unless owner?
    composition!(@parsed.options, items)

    Step.new(option: option, kind: item['kind'], command: item['command'], sha256: item['sha256'], draft_note_id: @target.id,
             reply: marker['reply'])
  end
  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Metrics/MethodLength

  # The bound target still exists with the bound digests, and its options and display pass.
  def target_marker
    marker = self.class.marker(@target)
    sha = Umi::Shumabit::SelectionOptions
    unless marker && sha.sha256(@target.content.to_s) == approval_binding['note_sha256'] &&
           sha.sha256(sha.canonical_json(marker)) == approval_binding['marker_sha256'] &&
           sha.valid?(marker['options'], marker) && sha.display_valid?(@target.content, marker)
      held!(:target_changed)
    end
    marker
  end

  # Every covered message is still an actual customer message, and the customer wrote nothing new since the draft.
  def membership!(marker)
    held!(:target_changed) unless self.class.valid_request_source?(@evidence, marker, @target)

    after = marker['eligible_after']
    covered = marker['covered_message_ids'] + Array(marker['origin_covered_message_ids'])
    held!(:member_deleted) unless covered.all? { |id| actual_member?(@evidence.message(id), after) }
    held!(:customer_wrote) unless @evidence.seen_digest_matches?(marker)
  end

  def actual_member?(message, after)
    message.present? && message.incoming? && !message.private? && message.sender_type == 'Contact' &&
      message.content_attributes['deleted'] != true && message.created_at.to_i > after
  end

  # The tail must match the draft's anchor or an earlier result of this approval. Only its own results may count
  # as public changes after the anchor.
  def tail!(options, record) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    own = Array(record&.dig('steps')).flat_map { |_, step| Array(step.is_a?(Hash) ? step.dig('result', 'message_ids') : nil) }
    tail = @evidence.tail
    anchor = @evidence.message(options['tail_message_id'])
    held!(:conversation_changed) unless tail && anchor && (tail.id == anchor.id || own.include?(tail.id))

    recent = @conversation.messages.where(private: false).where.not(message_type: :activity)
                          .where(created_at: anchor.created_at.change(usec: 0)..)
                          .select(:id, :created_at, :private, :message_type, :content_attributes)
    changed = recent.any? do |row|
      after?(row, anchor) && own.exclude?(row.id) && Umi::ShumabitReply::Evidence.selection_freshness_candidate?(row)
    end
    held!(:conversation_changed) if changed
  end

  def active?(kind)
    return false unless Umi::Shumabit::SelectionConfiguration.server_gate?(@conversation)
    return Umi::Shumabit::SelectionConfiguration.reply_inbox?(@conversation.inbox) if kind == 'reply'
    return true unless Umi::Shumabit::SelectionOptions::COMMERCE_KINDS.include?(kind)

    Umi::Shumabit::SelectionConfiguration.commerce_inbox?(@conversation.inbox_id)
  end

  # Chatwoot-verified kinds first, then at most one bridge-verified kind as the highest number; one draft-order option at
  # most, and never a draft create with a payment QR.
  def composition!(selected, items) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    held!(:invalid_selection) unless selected.uniq.length == selected.length && selected.all? { |number| number.between?(1, items.length) }

    kinds = selected.sort.map { |number| items[number - 1]['kind'] }
    bridge = kinds.select { |kind| BRIDGE_VERIFIED.include?(kind) }
    held!(:invalid_selection) if bridge.length > 1 || (bridge.one? && bridge.first != kinds.last)
    held!(:invalid_selection) if kinds.count { |kind| Umi::Shumabit::SelectionOptions::DRAFT_KINDS.include?(kind) } > 1
    held!(:invalid_selection) if kinds.include?('draft-order-create') && kinds.include?('payment-qr')
  end

  def order_key(message)
    [message.created_at.to_i, message.id]
  end

  def after?(message, other)
    (order_key(message) <=> order_key(other)) == 1
  end
end
