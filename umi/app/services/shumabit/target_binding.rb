# frozen_string_literal: true

# The target a bare-number approval binds when it is created. The approval has no id yet, so only messages already
# persisted in the conversation are read; all of them are earlier. The claim later checks that the target's id is
# lower than the approval's.
#
# Only trusted bridge marker notes count, and an option-bearing note is one whose options pass the strict checks. The
# open turn starts after the last public change that counts for selection freshness. A note is used when it carries
# the owner key, or when an earlier note's valid binding names it (an unclaimed approval or a closed tombstone).
# A deleted private note by a bridge author after an option-bearing note blocks it: it may have been a newer draft.
#
# With a reply reference, every supplied reference must resolve to exactly one message (a source id is not unique),
# all to the same option-bearing note, which must be the latest marker note with no deleted bridge note after it.
# Without one: no option-bearing note means no binding (the number is an ordinary note); otherwise only the latest
# option-bearing note can be bound, and never an older one. Stale or used is checked before a second open draft is
# counted. Results: nil, `{ invalid: reason }` (`no_target`, `stale_target`, `ambiguous_target`, `customer_wrote`)
# or the digests of the bound note.
class Umi::Shumabit::TargetBinding
  FIELDS = %i[id created_at private message_type sender_type sender_id source_id content_attributes].freeze

  def self.resolve(conversation, references)
    new(conversation, references).resolve
  end

  def initialize(conversation, references)
    @conversation = conversation
    @in_reply_to, @external_id = references
    @bridge_user_id = Umi::Shumabit::SelectionConfiguration.bridge_user_id
    @author_intervals = Umi::ShumabitReply::Configuration.bridge_author_intervals
    @evidence = Umi::ShumabitReply::Evidence.read(conversation, bridge_user_id: @bridge_user_id, author_intervals: @author_intervals)
    @rows = Message.where(conversation_id: conversation.id).reorder(nil).select(*FIELDS).to_a
  end

  def resolve
    @in_reply_to.nil? && @external_id.nil? ? bare : referenced
  end

  # Ask cards can approve an edited reply from a trusted draft without numbered options.
  def ask_binding(definite_failure_ids)
    target = notes.last
    return invalid('no_target') unless latest_reference?(target)
    return invalid('unsafe_draft') unless safe_reply?(target.marker)
    return invalid('member_deleted') if @evidence.deleted_member?(target)
    return invalid('customer_wrote') unless @evidence.seen_digest_matches?(target.marker)

    @public_rows = public_rows.reject { |row| definite_failure_ids.include?(row.id) }
    bind(target, bare: false)
  end

  private

  def latest_reference?(target)
    target && target.message.id == @in_reply_to && current?(target)
  end

  def safe_reply?(marker)
    marker['safety_flag'] == 'none' && %w[reply still_applies].include?(marker['outcome'])
  end

  def bare
    target = option_notes.last
    return if target.nil?
    return invalid('no_target') unless current?(target)

    bind(target, bare: true)
  end

  def referenced # rubocop:disable Metrics/CyclomaticComplexity
    ids = referenced_ids
    target = ids&.uniq&.one? && notes.find { |note| note.message.id == ids.first }
    return invalid('no_target') unless target && option_bearing?(target) && current?(target)

    bind(target, bare: false)
  end

  def bind(target, bare:)
    return invalid('no_target') unless Umi::Shumabit::Selection.valid_request_source?(@evidence, target.marker, target.message)
    return invalid('customer_wrote') if target.marker['staff_initiated'] == true && !@evidence.seen_digest_matches?(target.marker)
    return invalid('stale_target') if stale?(target)
    return invalid('ambiguous_target') if bare && competitors(target).any?

    binding_digests(target)
  end

  # The ids every supplied reference resolves to, or nil when one does not resolve to exactly one message. Any value
  # other than nil was supplied, so a blank or malformed one is unresolved, never absent.
  def referenced_ids # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    ids = []
    unless @in_reply_to.nil?
      id = reference_id(@in_reply_to)
      return unless id && @rows.any? { |row| row.id == id }

      ids << id
    end
    unless @external_id.nil?
      matches = @rows.select { |row| row.source_id.present? && row.source_id == @external_id.to_s }
      return unless matches.one?

      ids << matches.sole.id
    end
    ids
  end

  def reference_id(value)
    return value if value.is_a?(Integer)

    value.to_i if value.is_a?(String) && value.match?(Umi::SelectionReservedAttributes::NUMERIC_ID)
  end

  def notes
    @evidence.trusted_notes
  end

  def option_notes
    @option_notes ||= notes.select { |note| option_bearing?(note) }
  end

  def option_bearing?(note)
    Umi::Shumabit::SelectionOptions.valid?(note.marker['options'], note.marker)
  end

  # The latest marker note, with no deleted bridge note after it.
  def current?(note)
    notes.last.equal?(note) && @rows.none? { |row| deleted_bridge_note?(row) && after?(row, note.message) }
  end

  def deleted_bridge_note?(row)
    row.private? && row.sender_type == 'User' && row.content_attributes['deleted'] == true &&
      Umi::ShumabitReply::Evidence.bridge_author?(row, @bridge_user_id, @author_intervals)
  end

  def stale?(note)
    return true if @conversation.resolved? && note.marker['staff_initiated'] != true

    public_rows.any? { |row| after?(row, note.message) } || used?(note)
  end

  def used?(note)
    note.message.content_attributes[Umi::Shumabit::Selection::SOURCE].present? || bound_ids.include?(note.message.id)
  end

  def bound_ids
    @bound_ids ||= @rows.filter_map do |row|
      binding = row.content_attributes[Umi::SelectionReservedAttributes::BINDING]
      binding['draft_note_id'] if Umi::Shumabit::Selection.valid_binding?(binding)
    end
  end

  # Other unused option-bearing notes in the open turn, except the drafts the target supersedes.
  def competitors(target)
    turn_start = public_rows.max_by { |row| order_key(row) }
    chain = revision_chain(target)
    option_notes.reject do |note|
      note.equal?(target) || superseded?(note, target, chain) || used?(note) || (turn_start && !after?(note.message, turn_start))
    end
  end

  # Standalone requests replace earlier standalone drafts without a revision_of link.
  def superseded?(note, target, chain)
    chain.include?(note.message.id) ||
      (target.marker['staff_initiated'] == true && note.marker['staff_initiated'] == true && after?(target.message, note.message))
  end

  def revision_chain(note)
    ids = []
    while (id = note.marker['revision_of']).is_a?(Integer) && ids.exclude?(id)
      ids << id
      note = notes.find { |item| item.message.id == id }
      break unless note
    end
    ids
  end

  def public_rows
    @public_rows ||= @rows.select { |row| Umi::ShumabitReply::Evidence.selection_freshness_candidate?(row) }
  end

  def after?(row, other)
    (order_key(row) <=> order_key(other)) == 1
  end

  def order_key(row)
    [row.created_at.to_i, row.id]
  end

  def invalid(reason)
    { 'invalid' => reason }
  end

  def binding_digests(note)
    content = Message.where(id: note.message.id).pick(:content).to_s
    { 'draft_note_id' => note.message.id, 'note_sha256' => Umi::Shumabit::SelectionOptions.sha256(content),
      'marker_sha256' => Umi::Shumabit::SelectionOptions.sha256(Umi::Shumabit::SelectionOptions.canonical_json(note.marker)) }
  end
end
