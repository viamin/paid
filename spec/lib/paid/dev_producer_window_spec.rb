# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "timeout"
require_relative "../../../bin/lib/dev_producer_window"

# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
RSpec.describe Paid::DevProducerWindow do
  let(:window) { described_class.new(root, environment: { "RAILS_ENV" => "development" }, watch_interval: 0.05) }
  let(:journal) { File.join(root, "tmp/dev-producer-window.json") }
  let(:identity) { "a" * 64 }
  let(:error) { Paid::WorkerAdmission::AdmissionError }
  let(:root) { Dir.mktmpdir }
  let(:entries) do
    [
      entry("docker_orphan_cleanup"), entry("foo"), entry("bar"),
      entry("metric", default: false, explicit: true), entry("disabled", enabled: false),
      entry("never", default: false, enabled: false)
    ]
  end

  def entry(key, default: true, enabled: true, explicit: false)
    { "key" => key, "enabled_by_default" => default, "enabled" => enabled, "explicitly_enabled" => explicit }
  end

  def state = JSON.parse(File.read(journal))
  def save(value) = Paid::WorkerAdmission.write_json(journal, value)
  def expire = save(state.merge("opened_at" => Time.now.to_f - 61, "deadline" => Time.now.to_f - 1))

  def stop_watcher
    pid = state.dig("watcher", "pid")
    return unless pid && pid != Process.pid && Paid::WorkerAdmission.start_ticks(pid) == state.dig("watcher", "start_ticks")

    Process.kill("TERM", pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD, Errno::ENOENT
    nil
  end

  around do |example|
    begin
      FileUtils.mkdir_p(File.join(root, "bin"))
      File.write(File.join(root, "bin/rails"), <<~'RUBY')
        #!/usr/bin/env ruby
        require "json"
        script = ARGV.fetch(1)
        payload = STDIN.read
        request = JSON.parse(payload) unless payload.empty?
        File.open("tmp/calls", "a") { |file| file.puts(JSON.generate(request)) }
        exit 1 if File.exist?("tmp/fail")
        identity = ENV.fetch("PAID_TEST_PRODUCER_IDENTITY", "a" * 64)
        exit 1 if request && request.fetch("database_identity") != identity
        if script.include?("producer_baseline:")
          marker = "producer_baseline:"
          entries = JSON.parse(File.read("tmp/entries"))
        elsif script.include?("producer_paused:")
          marker = "producer_paused:"
          entries = request.fetch("entries") - (File.exist?("tmp/skip") ? ["bar"] : [])
          File.write("tmp/paused", JSON.generate(entries))
          exit 1 if File.exist?("tmp/fail_pause")
          exit if File.exist?("tmp/malformed")
          identity = "b" * 64 if File.exist?("tmp/foreign")
        else
          marker = "producer_restored:"
          records = request.fetch("entries")
          File.write("tmp/restored", JSON.generate(records))
          absent = File.exist?("tmp/absent") ? ["bar"] : []
          entries = {restored: records.map { |record| record.fetch("key") } - absent, absent: absent}
          identity = "b" * 64 if File.exist?("tmp/foreign_restore")
        end
        puts marker + JSON.generate(database_identity: identity, entries: entries)
      RUBY
      File.chmod(0o755, File.join(root, "bin/rails"))
      FileUtils.mkdir_p(File.join(root, "tmp"))
      File.write(File.join(root, "tmp/entries"), JSON.generate(entries))
      example.run
    ensure
      stop_watcher if File.file?(journal) && !File.symlink?(journal)
      FileUtils.remove_entry(root)
    end
  end

  def touch(name) = FileUtils.touch(File.join(root, "tmp", name))
  def calls = File.readlines(File.join(root, "tmp/calls")).map { |line| JSON.parse(line) }

  it "pauses only enabled non-retained keys and restores the exact records once" do
    result = window.open(120, retained: [ "foo" ])
    expect(result.fetch("owned")).to eq(%w[bar metric])
    expect(result.fetch("retained")).to eq(%w[docker_orphan_cleanup foo])
    expect(File.stat(journal).mode & 0o777).to eq(0o600)
    expect(File.stat(journal).uid).to eq(Process.uid)
    expect(calls.last.fetch("entries")).to eq(%w[bar metric])
    expect(window.release.fetch("phase")).to eq("restored")
    expect(calls.last.fetch("entries")).to eq([ entry("bar"), entry("metric", default: false, explicit: true) ])
    expect(window.release.fetch("phase")).to eq("restored")
    expect(calls.size).to eq(3)
  end

  it "tracks only keys still enabled at pause time and reports removed producers" do
    touch("skip")
    expect(window.open(120).fetch("owned")).to eq(%w[foo metric])
    window.release
    expect(calls.last.fetch("entries").length).to eq(2)
    File.unlink(File.join(root, "tmp/skip"))
    window.open(120)
    touch("absent")
    expect(window.release.fetch("absent")).to eq([ "bar" ])
  end

  it "refuses a concurrent open and reports a lost controller without extending the deadline" do
    result = window.open(120)
    stop_watcher
    expect(window.status).to include("phase" => "controller_lost", "deadline" => result.fetch("deadline"))
    expect { window.open(120) }.to raise_error(error, /already active/)
    expect(calls.length).to eq(2)
  end

  it "restores an expired journal before opening the next window" do
    original = window.open(120)
    stop_watcher
    expire
    expect(window.open(120).fetch("window_id")).not_to eq(original.fetch("window_id"))
    archived = File.join(root, "tmp/dev-producer-window-#{original.fetch('window_id')}.json")
    expect(JSON.parse(File.read(archived)).fetch("phase")).to eq("restored")
  end

  it "restores on expiry without an operator even after lock contention" do
    pid = window.open(120).dig("watcher", "pid")
    expect(Process.getsid(pid)).not_to eq(Process.getsid(0))
    Paid::WorkerAdmission.with_controller_lock(File.join(root, "tmp/dev-producer-window.lock")) { expire }
    Timeout.timeout(10) { Process.wait(pid) }
    expect(state.fetch("phase")).to eq("restored")
  end

  it "leaves a different window untouched" do
    window.open(120)
    stop_watcher
    expire
    window.watch("f" * 32)
    expect(state.fetch("phase")).to eq("active")
    expect(window.status.fetch("phase")).to eq("restored")
  end

  it "defers malformed, foreign and unsafe journals without touching entries" do
    window.open(120)
    stop_watcher
    original = state
    { "protocol" => 2, "kind" => "foreign", "database_identity" => "", "phase" => "other",
      "deadline" => "x", "owned" => %w[foo foo], "watcher" => nil, "baseline" => [] }.each do |key, value|
      save(original.merge(key => value))
      expect { window.status }.to raise_error(error)
      expect { window.release }.to raise_error(error)
    end
    save(original)
    File.chmod(0o644, journal)
    expect { window.status }.to raise_error(error)
    File.unlink(journal)
    File.symlink(File.join(root, "tmp/entries"), journal)
    expect { window.status }.to raise_error(Errno::ELOOP)
    expect(calls.size).to eq(2)
  end

  it "rejects unsafe deadlines and non-development environments before probing" do
    [ 59, 3601, Float::NAN ].each { |value| expect { window.open(value) }.to raise_error(error) }
    other = described_class.new(root, environment: { "RAILS_ENV" => "production" })
    expect { other.open(120) }.to raise_error(error, /development/)
    expect(File.exist?(File.join(root, "tmp/calls"))).to be(false)
  end

  it "rejects failed baseline evidence before creating a journal" do
    touch("fail")
    expect { window.open(120) }.to raise_error(error)
    expect(File.exist?(journal)).to be(false)
  end

  %w[fail_pause malformed foreign].each do |failure|
    it "restores the intended baseline after a #{failure} pause receipt" do
      touch(failure)
      expect { window.open(120) }.to raise_error(error)
      expect(state.fetch("phase")).to eq("restored")
      expect(calls.last.fetch("entries").map { |record| record.fetch("key") }).to match_array(%w[foo bar metric])
    end
  end

  it "rejects release and expired status against a different database" do
    window.open(120)
    stop_watcher
    expire
    other = described_class.new(root, environment: { "PAID_TEST_PRODUCER_IDENTITY" => "b" * 64 })
    original = File.read(journal)
    expect { other.release }.to raise_error(error)
    expect { other.status }.to raise_error(error)
    expect(File.read(journal)).to eq(original)
    expect(File.exist?(File.join(root, "tmp/restored"))).to be(false)
  end

  it "does not complete a journal on a foreign receipt" do
    window.open(120)
    stop_watcher
    touch("foreign_restore")
    expect { window.release }.to raise_error(error, /identity mismatch/)
    expect(state.fetch("phase")).to eq("active")
  end

  it "round-trips a maximum inventory over stdin for release and expiry" do
    records = Array.new(4096) { |index| entry("producer_#{index}_#{'x' * 180}") }
    File.write(File.join(root, "tmp/entries"), JSON.generate(records))
    window.open(120)
    stop_watcher
    expect(window.release.fetch("restored").size).to eq(4096)
    window.open(120)
    stop_watcher
    expire
    expect(window.status.fetch("restored").size).to eq(4096)
  end
end
