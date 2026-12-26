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
    pause = receipt("PAUSE_PROBE", retained_keys)

    expect(pause).to match_array(retained_keys)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_ENABLED)).not_to include(*retained_keys)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_DISABLED)).to include(*retained_keys)
    expect(described_class.all.select { |entry| retained_keys.include?(entry.key.to_s) }.map(&:enabled?)).to all(be(false))

    restoration = receipt("RESTORE_PROBE", baseline.select { |record| retained_keys.include?(record.fetch("key")) })

    expect_restoration(restoration, retained_keys)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_ENABLED)).to match_array(expected_enabled)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_DISABLED)).to match_array(expected_disabled)
    expect(described_class.all.select { |entry| retained_keys.include?(entry.key.to_s) }.map(&:enabled?)).to all(be(true))
  ensure
    restore_setting(GoodJob::Setting::CRON_KEYS_ENABLED, original_enabled)
    restore_setting(GoodJob::Setting::CRON_KEYS_DISABLED, original_disabled)
  end

  private

  def receipt(probe, argument = nil)
    original_arguments = ARGV.dup
    original_stdout = $stdout
    stream = StringIO.new
    ARGV.replace([ JSON.generate(argument) ]) if argument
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
    ARGV.replace(original_arguments)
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
    source = Rails.root.join("bin/lib/dev_producer_window.py").read
    body = source.match(/^#{probe} = '''\n(?<body>.*?)^'''$/m)[:body]
    body.sub("Rails.env.development?", "Rails.env.test?")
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
