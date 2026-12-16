# frozen_string_literal: true

# Loader settings. Only an absent InstallationConfig means off; a present but invalid one disables every Suggest reply
# answer instead of falling back to native generation, so a typo can never send a listed inbox to a model.
class Umi::ShumabitReply::Configuration
  NAME = 'UMI_SHUMABIT_REPLY'
  DEFAULT_WAIT_SECONDS = 40
  # The hold must end inside the proxy's 50-second response ceiling.
  MAX_WAIT_SECONDS = 45
  AUTHOR_INTERVALS = 'UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS'
  MAX_AUTHOR_INTERVALS = 16
  # A fence is taken from the Rails clock and may run ahead of a host clock by this much.
  AUTHOR_FENCE_SKEW_SECONDS = 60
  INSTANT = '\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z'
  # `<id>@<from>..<until>[/linked]`, either bound empty for an open end. The bridge records whether linked mentions were
  # recognised in that interval; Chatwoot recognises no mentions, so it accepts the flag and does not use it.
  AUTHOR_INTERVAL = %r{\A([1-9]\d*)@(#{INSTANT})?\.\.(#{INSTANT})?(?:/linked)?\z}

  # One user's time as the bridge, in whole seconds: from inclusive, to exclusive, nil for an open end.
  AuthorInterval = Data.define(:user_id, :from, :to) do
    def cover?(sender_id, at)
      sender_id == user_id && (from.nil? || from <= at) && (to.nil? || at < to)
    end
  end
  InvalidAuthorIntervals = Class.new(StandardError)

  def self.current
    record = InstallationConfig.find_by(name: NAME)
    new(record&.value, present: !record.nil?)
  end

  def self.bridge_user_id
    value = ENV.fetch('UMI_COMMERCE_BRIDGE_USER_ID', nil).to_s
    value.match?(/\A[1-9]\d*\z/) ? value.to_i : nil
  end

  # Which user was the bridge at each second, read with the bridge's own rules so both trust the same notes. Unset or
  # empty gives nil: the live bridge user is the only author, at any time. A value the bridge would refuse gives no
  # author at all, so no note counts as a bridge draft, and logs a warning. Chatwoot keeps no history of earlier values,
  # so the append-only rule for changes is enforced where the value is rolled out, not here.
  def self.bridge_author_intervals
    value = ENV.fetch(AUTHOR_INTERVALS, '')
    return if value.empty?

    parse_author_intervals(value)
  rescue InvalidAuthorIntervals => e
    Rails.logger.warn("[umi-shumabit-reply] #{AUTHOR_INTERVALS} refused, no note counts as a bridge draft: #{e.message}")
    []
  end

  def self.parse_author_intervals(value) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    entries = value.split(',', -1)
    raise InvalidAuthorIntervals, 'needs 1 to 16 entries' unless entries.size.between?(1, MAX_AUTHOR_INTERVALS)

    intervals = entries.map do |entry|
      match = AUTHOR_INTERVAL.match(entry)
      raise InvalidAuthorIntervals, 'malformed entry' unless match

      # The bridge reads ids as JavaScript numbers, so a larger id is one it refuses.
      user_id = match[1].to_i
      raise InvalidAuthorIntervals, 'user id out of range' if user_id > Umi::ShumabitReply::Evidence::MAX_SAFE_INTEGER

      AuthorInterval.new(user_id: user_id, from: match[2] && instant(match[2]), to: match[3] && instant(match[3]))
    end
    # Each entry starts where the previous one ends, so only the first start and the last end can be open.
    unless intervals.each_cons(2).all? { |previous, following| previous.to && following.from == previous.to } && intervals.last.to.nil?
      raise InvalidAuthorIntervals, 'entries are not contiguous with one open end'
    end
    raise InvalidAuthorIntervals, 'an entry ends before it starts' if intervals.any? { |item| item.from && item.to && item.from >= item.to }

    limit = Time.current.to_i + AUTHOR_FENCE_SKEW_SECONDS
    raise InvalidAuthorIntervals, 'a bound is in the future' if intervals.flat_map { |item| [item.from, item.to] }.compact.any? { |at| at > limit }
    raise InvalidAuthorIntervals, 'the open entry is not the bridge user' unless intervals.last.user_id == bridge_user_id

    intervals
  end

  # Only a real UTC calendar time that prints back to the same text, as the bridge checks its instants.
  def self.instant(text)
    time = Time.utc(*text.scan(/\d+/).map(&:to_i))
    raise InvalidAuthorIntervals, 'invalid instant' unless time.strftime('%Y-%m-%dT%H:%M:%SZ') == text

    time.to_i
  rescue ArgumentError
    raise InvalidAuthorIntervals, 'invalid instant'
  end
  private_class_method :parse_author_intervals, :instant

  def initialize(value, present:)
    @value = value
    @present = present
  end

  # A stored row with an empty or malformed value is present, so it is invalid rather than off.
  def off?
    !@present
  end

  def valid? # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    return false unless @value.is_a?(Hash)

    inbox_ids = @value['inbox_ids']
    cutoff = @value['eligible_after_ms']
    inbox_ids.is_a?(Array) && inbox_ids.all? { |id| id.is_a?(Integer) && id.positive? } &&
      cutoff.is_a?(Integer) && !cutoff.negative? && wait_seconds.is_a?(Integer) && wait_seconds.between?(1, MAX_WAIT_SECONDS)
  end

  def listed?(inbox_id)
    valid? && @value['inbox_ids'].include?(inbox_id)
  end

  # The bridge's cutoff is a millisecond instant; message timestamps compare in whole seconds, as the bridge floors it.
  def eligible_after
    @value['eligible_after_ms'] / 1000
  end

  def wait_seconds
    @value.fetch('wait_seconds', DEFAULT_WAIT_SECONDS)
  end

  def bridge_url
    ENV.fetch('UMI_SHUMABIT_BRIDGE_URL', nil).presence
  end

  def bridge_user_id
    self.class.bridge_user_id
  end

  def bridge_author_intervals
    self.class.bridge_author_intervals
  end

  def ready?
    bridge_url.present? && bridge_user_id.present?
  end
end
