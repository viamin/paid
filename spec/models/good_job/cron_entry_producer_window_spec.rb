# frozen_string_literal: true

require "rails_helper"
require "json"
require "open3"
require "stringio"
require "tempfile"

RSpec.describe GoodJob::CronEntry do
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
  it "round-trips every retained producer through the real GoodJob API" do
    original_enabled = GoodJob::Setting.find_by(key: GoodJob::Setting::CRON_KEYS_ENABLED)&.value
    original_disabled = GoodJob::Setting.find_by(key: GoodJob::Setting::CRON_KEYS_DISABLED)&.value
    retained_keys, expected_enabled, expected_disabled = prepare_retained_producers(original_enabled, original_disabled)

    baseline = receipt("BASELINE_PROBE")
    pause = receipt("PAUSE_PROBE", { database_identity: baseline.fetch("database_identity"), entries: retained_keys }).fetch("entries")

    expect(pause).to match_array(retained_keys)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_ENABLED)).not_to include(*retained_keys)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_DISABLED)).to include(*retained_keys)
    expect(described_class.all.select { |entry| retained_keys.include?(entry.key.to_s) }.map(&:enabled?)).to all(be(false))

    restoration = receipt("RESTORE_PROBE", {
      database_identity: baseline.fetch("database_identity"),
      entries: baseline.fetch("entries").select { |record| retained_keys.include?(record.fetch("key")) }
    }).fetch("entries")

    expect_restoration(restoration, retained_keys)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_ENABLED)).to match_array(expected_enabled)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_DISABLED)).to match_array(expected_disabled)
    expect(described_class.all.select { |entry| retained_keys.include?(entry.key.to_s) }.map(&:enabled?)).to all(be(true))
  ensure
    restore_setting(GoodJob::Setting::CRON_KEYS_ENABLED, original_enabled)
    restore_setting(GoodJob::Setting::CRON_KEYS_DISABLED, original_disabled)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
  it "rejects a different database identity before either mutation" do
    baseline = receipt("BASELINE_PROBE")
    expect(baseline.fetch("database_identity")).to match(/\A[0-9a-f]{64}\z/)
    original_enabled = setting_value(GoodJob::Setting::CRON_KEYS_ENABLED)
    original_disabled = setting_value(GoodJob::Setting::CRON_KEYS_DISABLED)
    records = baseline.fetch("entries").select { |entry| entry.fetch("enabled") }

    { "PAUSE_PROBE" => records.pluck("key"), "RESTORE_PROBE" => records }.each do |probe, entries|
      expect { receipt(probe, { database_identity: "0" * 64, entries: }) }
        .to raise_error("Producer database changed")
      expect(setting_value(GoodJob::Setting::CRON_KEYS_ENABLED)).to eq(original_enabled)
      expect(setting_value(GoodJob::Setting::CRON_KEYS_DISABLED)).to eq(original_disabled)
    end
  end

  private

  def receipt(probe, argument = nil)
    original_stdin = $stdin
    original_stdout = $stdout
    stream = StringIO.new
    $stdin = StringIO.new(JSON.generate(argument)) if argument
    $stdout = stream
    Tempfile.create([ "dev_producer_window_probe", ".rb" ]) do |file|
      file.write(probe_source(probe))
      file.flush
      load file.path
    end
    output = stream.string
    JSON.parse(output.lines.find { |line| line.start_with?(marker(probe)) }.delete_prefix(marker(probe)))
  ensure
    $stdout = original_stdout
    $stdin = original_stdin
  end

  def retained_producer_keys
    output, status = Open3.capture2e(
      { "PYTHONPATH" => Rails.root.join("bin/lib").to_s },
      "python3", "-c", "import json; from dev_producer_window import RETAINED_PRODUCERS; print(json.dumps(RETAINED_PRODUCERS))"
    )
    raise output unless status.success?

    JSON.parse(output)
  end

  def prepare_retained_producers(original_enabled, original_disabled)
    retained_keys = retained_producer_keys
    expect(described_class.all.map { |entry| entry.key.to_s }).to include(*retained_keys)
    expected_enabled = [ *original_enabled.to_a, *retained_keys ].uniq
    expected_disabled = original_disabled.to_a - retained_keys
    set_setting(GoodJob::Setting::CRON_KEYS_ENABLED, expected_enabled)
    set_setting(GoodJob::Setting::CRON_KEYS_DISABLED, expected_disabled)
    [ retained_keys, expected_enabled, expected_disabled ]
  end

  def expect_restoration(restoration, retained_keys)
    expect(restoration.fetch("restored")).to match_array(retained_keys)
    expect(restoration.fetch("absent")).to be_empty
  end

  def probe_source(probe)
    source, status = Open3.capture2e(
      { "PYTHONPATH" => Rails.root.join("bin/lib").to_s },
      "python3", "-c", "import dev_producer_window; print(getattr(dev_producer_window, '#{probe}'))"
    )
    raise source unless status.success?

    source.gsub("Rails.env.development?", "Rails.env.test?")
  end

  def marker(probe)
    { "BASELINE_PROBE" => "producer_baseline:", "PAUSE_PROBE" => "producer_paused:",
      "RESTORE_PROBE" => "producer_restored:" }.fetch(probe)
  end

  def setting_value(key)
    GoodJob::Setting.find_by(key:)&.value || []
  end

  def set_setting(key, value)
    GoodJob::Setting.find_or_initialize_by(key:).update!(value:)
  end

  def restore_setting(key, value)
    return GoodJob::Setting.find_by(key:)&.destroy! if value.nil?

    set_setting(key, value)
  end
end
