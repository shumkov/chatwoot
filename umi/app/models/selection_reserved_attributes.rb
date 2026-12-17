# frozen_string_literal: true

# UMI patch: content_attributes keys that only the numbered-action services may write.
#
# - `umi_selection_binding` and `umi_selection` on approval notes: the target bound when the approval was created, and
#   the claim record of its steps;
# - `umi_selection_source_id` on target notes: the one approval that used the note;
# - `umi_shumabit_reply` on public messages: the approved reply a numbered step created.
#
# A create drops any value a client, job or service supplied, and an update keeps the previous values whatever it
# supplies (native delete and retry included), unless the write runs inside Umi::SelectionReservedAttributes.write.
# Stripping runs whatever the feature settings say, so no client can plant a binding or a claim record.
#
# A signed-in, non-bridge private note that is a bare-number approval, created while the server gate is on, gets its
# binding here, once, from Umi::Shumabit::TargetBinding: the digests of the bound draft, `{ invalid: reason }`, or
# nothing when the conversation has no numbered draft at all. Only the text as typed counts: a note that Liquid
# rendering would change is not bound. A note without a binding can never be claimed, so a binding is never added
# later, and an edit of a bound note's content (other than the native delete) turns its binding into
# `{ invalid: 'no_target' }`. Writes that skip callbacks
# (update_column, insert_all) are not guarded.
module Umi::SelectionReservedAttributes
  extend ActiveSupport::Concern

  KEYS = %w[umi_selection_binding umi_selection umi_selection_source_id umi_shumabit_reply].freeze
  BINDING = 'umi_selection_binding'
  STATE = :umi_selection_reserved_write
  NO_TARGET = { 'invalid' => 'no_target' }.freeze
  NUMERIC_ID = /\A[1-9]\d*\z/

  # Lets the numbered-action services write the reserved keys while the block runs, on this thread only.
  def self.write
    previous = ActiveSupport::IsolatedExecutionState[STATE]
    ActiveSupport::IsolatedExecutionState[STATE] = true
    yield
  ensure
    ActiveSupport::IsolatedExecutionState[STATE] = previous
  end

  def self.writing?
    ActiveSupport::IsolatedExecutionState[STATE] == true
  end

  included do
    # The native in_reply_to resolution runs before save and turns an unresolved reference into nil, and Liquid renders
    # the content before create, so the references and the text the client supplied are read before both.
    before_validation :capture_selection_input, on: :create
    before_create :strip_reserved_selection_attributes
    before_create :bind_selection_target
    before_update :keep_reserved_selection_attributes
  end

  private

  def capture_selection_input
    attributes = content_attributes.to_h.with_indifferent_access
    @umi_selection_reply_references = attributes.values_at(:in_reply_to, :in_reply_to_external_id)
    @umi_selection_typed_content = content
  end

  def strip_reserved_selection_attributes
    return if Umi::SelectionReservedAttributes.writing?

    attributes = content_attributes.to_h.with_indifferent_access
    self.content_attributes = attributes.except(*KEYS) if KEYS.any? { |key| attributes.key?(key) }
  end

  # The stored values are read under a row lock rather than from this object, so an update built from a copy loaded
  # before a selection write cannot drop that write. An edited approval loses its binding; the native delete keeps it
  # so the run can still be closed.
  def keep_reserved_selection_attributes # rubocop:disable Metrics/CyclomaticComplexity
    return if Umi::SelectionReservedAttributes.writing? || !(content_attributes_changed? || content_changed?)

    previous = Message.unscoped.where(id: id).lock.pick(:content_attributes).to_h.with_indifferent_access
    attributes = content_attributes.to_h.with_indifferent_access
    kept = attributes.except(*KEYS).merge(previous.slice(*KEYS))
    kept[BINDING] = NO_TARGET.dup if content_changed? && kept.key?(BINDING) && kept['deleted'] != true
    self.content_attributes = kept unless kept == attributes
  end

  # The references and text the client supplied were read before native resolution and rendering; without them, the
  # note is bound to nothing valid.
  def bind_selection_target
    return unless selection_approval

    references = defined?(@umi_selection_reply_references) ? @umi_selection_reply_references : nil
    binding = references ? Umi::Shumabit::TargetBinding.resolve(conversation, references) : NO_TARGET.dup
    self.content_attributes = content_attributes.to_h.with_indifferent_access.merge(BINDING => binding) if binding
  end

  def selection_approval # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    return unless private? && outgoing? && sender_type == 'User' && sender_id != Umi::Shumabit::SelectionConfiguration.bridge_user_id
    return unless content_attributes.to_h.with_indifferent_access[Umi::SignedInNoteProvenance::KEY] == sender_id
    return unless conversation && Umi::Shumabit::SelectionConfiguration.server_gate?(conversation)
    return unless defined?(@umi_selection_typed_content) && content == @umi_selection_typed_content

    Umi::Shumabit::Approval.parse(content)
  end
end
