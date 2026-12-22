# frozen_string_literal: true

require "rails_helper"
require "json"
require "stringio"

RSpec.describe GoodJob::CronEntry do
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
  it "round-trips explicit enabled membership through the real GoodJob API" do
    entry = described_class.all.find { |candidate| candidate.key.to_s == "docker_orphan_cleanup" }
    original_enabled = GoodJob::Setting.find_by(key: GoodJob::Setting::CRON_KEYS_ENABLED)&.value
    original_disabled = GoodJob::Setting.find_by(key: GoodJob::Setting::CRON_KEYS_DISABLED)&.value
    set_setting(GoodJob::Setting::CRON_KEYS_ENABLED, [ *original_enabled.to_a, entry.key.to_s ].uniq)
    set_setting(GoodJob::Setting::CRON_KEYS_DISABLED, original_disabled.to_a - [ entry.key.to_s ])

    baseline = receipt("BASELINE_PROBE")
    pause = receipt("PAUSE_PROBE", [ entry.key.to_s ])

    expect(pause).to eq([ entry.key.to_s ])
    expect(setting_value(GoodJob::Setting::CRON_KEYS_ENABLED)).not_to include(entry.key.to_s)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_DISABLED)).to include(entry.key.to_s)
    expect(entry.enabled?).to be(false)

    restoration = receipt("RESTORE_PROBE", baseline.select { |record| record.fetch("key") == entry.key.to_s })

    expect(restoration).to eq("restored" => [ entry.key.to_s ], "absent" => [])
    expect(setting_value(GoodJob::Setting::CRON_KEYS_ENABLED)).to include(entry.key.to_s)
    expect(setting_value(GoodJob::Setting::CRON_KEYS_DISABLED)).not_to include(entry.key.to_s)
    expect(entry.enabled?).to be(true)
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
    eval(probe_source(probe), binding, __FILE__, __LINE__)
    output = stream.string
    JSON.parse(output.lines.find { |line| line.start_with?(marker(probe)) }.delete_prefix(marker(probe)))
  ensure
    $stdout = original_stdout
    ARGV.replace(original_arguments)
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
