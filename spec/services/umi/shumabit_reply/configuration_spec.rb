# frozen_string_literal: true

require 'rails_helper'

# Author intervals say which user was the bridge at each whole second. Chatwoot reads them with the bridge's grammar
# and rules, so both trust the same notes; a value the bridge would refuse leaves Chatwoot with no marker author.
RSpec.describe 'Umi::ShumabitReply::Configuration' do
  let(:configuration) { Umi::ShumabitReply::Configuration.new(nil, present: false) }
  let(:interval) { Umi::ShumabitReply::Configuration::AuthorInterval }
  let(:fence) { '2026-12-20T03:00:05Z' }
  let(:rollback) { '2026-12-22T05:10:09Z' }
  let(:cutover_value) { "1@..#{fence},42@#{fence}../linked" }
  let(:rollback_value) { "1@..#{fence},42@#{fence}..#{rollback}/linked,1@#{rollback}.." }
  let(:now) { Time.iso8601('2026-12-23T00:00:00Z') }

  around do |example|
    travel_to(now) do
      with_modified_env(UMI_COMMERCE_BRIDGE_USER_ID: '42', UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: nil) { example.run }
    end
  end

  before { allow(Rails.logger).to receive(:warn) }

  it 'gives no intervals when the setting is unset or empty, so the live bridge user stays the only author' do
    expect(configuration.bridge_author_intervals).to be_nil
    with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: '') do
      expect(configuration.bridge_author_intervals).to be_nil
    end
    expect(Rails.logger).not_to have_received(:warn)
  end

  it 'parses the cutover and rollback values into half-open whole-second intervals, ignoring the linked flag' do
    at = Time.iso8601(fence).to_i
    back = Time.iso8601(rollback).to_i
    with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: cutover_value) do
      expect(configuration.bridge_author_intervals).to eq([interval.new(user_id: 1, from: nil, to: at), interval.new(user_id: 42, from: at, to: nil)])
    end
    with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: "1@..#{fence},42@#{fence}..") do
      expect(configuration.bridge_author_intervals.map(&:to_h)).to eq([{ user_id: 1, from: nil, to: at }, { user_id: 42, from: at, to: nil }])
    end
    with_modified_env(UMI_COMMERCE_BRIDGE_USER_ID: '1', UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: rollback_value) do
      expect(configuration.bridge_author_intervals).to eq([interval.new(user_id: 1, from: nil, to: at), interval.new(user_id: 42, from: at, to: back),
                                                           interval.new(user_id: 1, from: back, to: nil)])
    end
    with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: '42@..') do
      expect(configuration.bridge_author_intervals).to eq([interval.new(user_id: 42, from: nil, to: nil)])
    end
    with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: "9007199254740991@..#{fence},42@#{fence}..") do
      expect(configuration.bridge_author_intervals.first).to eq(interval.new(user_id: 9_007_199_254_740_991, from: nil, to: at))
    end
    expect(Rails.logger).not_to have_received(:warn)
  end

  it 'accepts 16 contiguous entries and refuses 17' do
    fences = (1..16).map { |step| (Time.iso8601(fence) + step.minutes).utc.iso8601 }
    entries = ["1@..#{fences[0]}"] + (1..14).map { |index| "#{index.even? ? 1 : 42}@#{fences[index - 1]}..#{fences[index]}" }
    with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: (entries + ["42@#{fences[14]}.."]).join(',')) do
      expect(configuration.bridge_author_intervals.size).to eq(16)
    end
    with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: (entries + ["1@#{fences[14]}..#{fences[15]}", "42@#{fences[15]}.."]).join(',')) do
      expect(configuration.bridge_author_intervals).to eq([])
    end
  end

  it 'refuses every value the bridge refuses at startup, leaving no marker author and logging a warning' do
    later = '2026-12-20T03:00:06Z'
    invalid = [
      # User ids: positive canonical decimals only, with no spaces anywhere, within JavaScript's safe integers.
      "9007199254740992@..#{fence},42@#{fence}../linked", "1@..#{fence},9007199254740992@#{fence}..",
      '0@..', '042@..', "1@..#{fence},042@#{fence}..", '-42@..', '42.0@..', 'abc@..', ' 42@..', '42@.. ', "1@..#{fence}, 42@#{fence}..",
      # Instants: the strict whole-second UTC form, and only real calendar times.
      '42@2026-12-20T03:00:05..', '42@2026-12-20 03:00:05Z..', '42@2026-12-20T03:00:05.000Z..', '42@2026-12-20T03:00:05+00:00..',
      '42@20261220T030005Z..', '1@..2026-02-30T00:00:00Z,42@2026-02-30T00:00:00Z..', '1@..2026-12-20T24:00:00Z,42@2026-12-20T24:00:00Z..',
      '1@..2026-12-20T03:00:60Z,42@2026-12-20T03:00:60Z..',
      # Grammar: separators, empty entries and suffixes.
      ' ', "1@..#{fence},,42@#{fence}..", '42@..,', ',42@..', '42..', '42@.', "1@..#{fence};42@#{fence}..", '42@../Linked', '42@../linked/linked',
      '42@../unlinked', '42@../',
      # Shape: open ends, gaps, overlaps, order and inverted intervals.
      "1@..#{fence},42@..", "1@..#{fence},42@#{later}..", "1@..#{later},42@#{fence}..", '1@..,42@..', "1@..#{fence},42@#{fence}..#{later}",
      "7@#{fence}..#{rollback},1@..#{fence},42@#{rollback}..", "1@..#{rollback},7@#{rollback}..#{fence},42@#{fence}..",
      "1@..#{fence},7@#{fence}..#{fence},42@#{fence}..",
      # The last open entry must be the live bridge user.
      "1@..#{fence},7@#{fence}..", "42@..#{fence},1@#{fence}.."
    ]
    invalid.each do |value|
      with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: value) do
        expect(configuration.bridge_author_intervals).to eq([]), value.inspect
      end
    end
    expect(Rails.logger).to have_received(:warn).with(a_string_including('UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS')).exactly(invalid.size).times
  end

  it 'refuses intervals when the live bridge user is unset or not a canonical id' do
    ['', '042', 'abc', nil].each do |bridge_user_id|
      with_modified_env(UMI_COMMERCE_BRIDGE_USER_ID: bridge_user_id, UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: cutover_value) do
        expect(configuration.bridge_author_intervals).to eq([]), bridge_user_id.inspect
      end
    end
  end

  it 'allows a bound up to 60 seconds after the clock, for host-versus-Rails skew, and refuses one further' do
    with_modified_env(UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: cutover_value) do
      { 59 => 2, 60 => 2, 61 => 0 }.each do |ahead, size|
        travel_to(Time.iso8601(fence) - ahead.seconds)
        expect(configuration.bridge_author_intervals.size).to eq(size), "#{ahead} s ahead"
      end
    end
    with_modified_env(UMI_COMMERCE_BRIDGE_USER_ID: '1', UMI_COMMERCE_BRIDGE_AUTHOR_INTERVALS: rollback_value) do
      travel_to(Time.iso8601(rollback) - 61.seconds)
      expect(configuration.bridge_author_intervals).to eq([])
      travel_to(Time.iso8601(rollback) - 60.seconds)
      expect(configuration.bridge_author_intervals.size).to eq(3)
    end
  end
end
