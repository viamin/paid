# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "timeout"
require_relative "../support/exec_tmpdir"

RSpec.describe "bin/dev-good-job-worker" do # rubocop:disable RSpec/DescribeClass
  include ExecTmpdir

  let(:dir) { Dir.mktmpdir("dev-good-job", exec_tmpdir) }
  let(:script) { File.join(dir, "bin/dev-good-job-worker") }
  let(:readiness) { File.join(dir, "ready") }
  let(:env) { { "WORKER_READINESS_FILE" => readiness, "PAID_GOOD_JOB_RESTART_DELAY_SECONDS" => "0" } }

  around do |example|
    FileUtils.mkdir_p(File.join(dir, "bin"))
    source = File.expand_path("../../bin/dev-good-job-worker", __dir__)
    FileUtils.cp(source, script) if File.exist?(source)
    example.run
  ensure
    FileUtils.remove_entry(dir)
  end

  # @spec RAILS-CONTROL-PLANE-041
  it "bounds retries, removes stale readiness, and never overlaps children" do
    write_worker(<<~RUBY)
      abort "stale readiness" if File.exist?(ENV.fetch("WORKER_READINESS_FILE"))
      File.write(ENV.fetch("WORKER_READINESS_FILE"), Process.pid)
      File.open("children", "a") { |f| f.puts Process.pid }
      exit 1
    RUBY
    _stdout, stderr, status = Open3.capture3(env, script, chdir: dir)

    expect(status.exitstatus).to eq(1)
    expect(File.readlines(File.join(dir, "children")).size).to eq(4)
    expect(stderr).to include("stopping automatic recovery")
    expect(File.exist?(readiness)).to be(false)
    File.readlines(File.join(dir, "children")).each do |pid|
      expect { Process.kill(0, Integer(pid)) }.to raise_error(Errno::ESRCH)
    end
  end

  # @spec RAILS-CONTROL-PLANE-041
  it "restarts a completed health shutdown only after the old process exits" do
    write_worker(<<~RUBY)
      count = File.exist?("count") ? Integer(File.read("count")) : 0
      File.write("count", count + 1)
      exit 0 if count.zero?
      trap("TERM") { exit 0 }
      puts Process.pid
      $stdout.flush
      reader, writer = IO.pipe
      reader.read
      writer.close
    RUBY
    with_wrapper do |stdout, _stderr, waiter|
      child = Integer(stdout.gets)
      Process.kill("TERM", waiter.pid)
      expect(waiter.value.exitstatus).to eq(0)
      expect(File.read(File.join(dir, "count"))).to eq("2")
      expect { Process.kill(0, child) }.to raise_error(Errno::ESRCH)
    end
  end

  # @spec RAILS-CONTROL-PLANE-041
  %w[INT TERM].each do |signal|
    it "stops the booting child on #{signal} without retrying" do
      write_worker(<<~RUBY)
        Signal.trap("INT", "IGNORE")
        puts Process.pid
        $stdout.flush
        reader, writer = IO.pipe
        reader.read
        writer.close
      RUBY
      with_wrapper do |stdout, _stderr, waiter|
        child = Integer(stdout.gets)
        Process.kill(signal, waiter.pid)
        expect(waiter.value.exitstatus).to eq(0)
        expect { Process.kill(0, child) }.to raise_error(Errno::ESRCH)
      end
    end
  end

  # @spec RAILS-CONTROL-PLANE-041
  it "interrupts backoff without spawning another child" do
    write_worker('File.open("children", "a") { |f| f.puts Process.pid }; exit 1')
    with_wrapper(env.merge("PAID_GOOD_JOB_RESTART_DELAY_SECONDS" => "60")) do |_stdout, stderr, waiter|
      expect(stderr.gets).to include("restarting in 60s")
      Process.kill("TERM", waiter.pid)
      expect(waiter.value.exitstatus).to eq(0)
      expect(File.readlines(File.join(dir, "children")).size).to eq(1)
    end
  end

  # @spec RAILS-CONTROL-PLANE-041
  it "rejects invalid backoff without leaving a stale ready marker" do
    File.write(readiness, "old worker")
    write_worker('File.write("started", "yes")')
    _stdout, _stderr, status = Open3.capture3(env.merge("PAID_GOOD_JOB_RESTART_DELAY_SECONDS" => "invalid"),
      script, chdir: dir)

    expect(status.exitstatus).to eq(2)
    expect(File.exist?(readiness)).to be(false)
    expect(File.exist?(File.join(dir, "started"))).to be(false)
  end

  # @spec RAILS-CONTROL-PLANE-054
  it "rejects invalid heartbeat watchdog settings without leaving a stale ready marker" do
    File.write(readiness, "old worker")
    write_worker('File.write("started", "yes")')
    invalid_settings = [
      { "PAID_GOOD_JOB_HEARTBEAT_WATCHDOG_SECONDS" => "soon" },
      { "PAID_GOOD_JOB_HEARTBEAT_POLL_SECONDS" => "0" }
    ]
    invalid_settings.each do |setting|
      _stdout, _stderr, status = Open3.capture3(env.merge(setting), script, chdir: dir)

      expect(status.exitstatus).to eq(2)
      expect(File.exist?(readiness)).to be(false)
      expect(File.exist?(File.join(dir, "started"))).to be(false)
    end
  end

  # @spec RAILS-CONTROL-PLANE-054
  it "recovers a live child whose readiness heartbeat goes stale" do
    write_worker(stale_then_heartbeating_worker_source)
    with_wrapper(heartbeat_watchdog_env) do |stdout, stderr, waiter|
      first = Integer(stdout.gets)
      Timeout.timeout(10) do
        expect(stderr.gets).to include("readiness heartbeat is stale")
      end
      replacement = Integer(stdout.gets)
      expect(replacement).not_to eq(first)
      3.times { expect(stdout.gets).to eq("beat\n") }
      expect(File.readlines(File.join(dir, "signals")).map(&:strip)).to eq([ "TERM" ])
      expect(File.read(File.join(dir, "count"))).to eq("2")
      expect { Process.kill(0, first) }.to raise_error(Errno::ESRCH)
      expect(waiter.alive?).to be(true)
    end
  end

  # @spec RAILS-CONTROL-PLANE-054
  it "leaves a heartbeat-fresh idle worker running" do
    write_worker(heartbeating_worker_source)
    with_wrapper(heartbeat_watchdog_env) do |stdout, _stderr, waiter|
      Integer(stdout.gets)
      12.times { expect(stdout.gets).to eq("beat\n") }
      expect(File.readlines(File.join(dir, "children")).size).to eq(1)
      expect(File.exist?(File.join(dir, "signals"))).to be(false)
      expect(waiter.alive?).to be(true)
    end
  end

  # @spec RAILS-CONTROL-PLANE-054
  it "forces a stale unresponsive child within the stop bound and replaces it" do
    write_worker(unresponsive_then_heartbeating_worker_source)
    fast_stop = heartbeat_watchdog_env(
      "GOOD_JOB_SHUTDOWN_TIMEOUT" => "0",
      "GOOD_JOB_FORCE_EXIT_BUFFER_SECONDS" => "0"
    )
    with_wrapper(fast_stop) do |stdout, stderr, _waiter|
      first = Integer(stdout.gets)
      Timeout.timeout(12) do
        expect(stderr.gets).to include("readiness heartbeat is stale")
        replacement = Integer(stdout.gets)
        expect(replacement).not_to eq(first)
        expect(stdout.gets).to eq("beat\n")
      end
      expect { Process.kill(0, first) }.to raise_error(Errno::ESRCH)
    end
  end

  # @spec RAILS-CONTROL-PLANE-054
  it "does not let a stale marker shorten an operator-requested drain" do
    write_worker(slow_draining_worker_source)
    with_wrapper(heartbeat_watchdog_env) do |stdout, _stderr, waiter|
      Integer(stdout.gets)
      Process.kill("TERM", waiter.pid)
      expect(waiter.value.exitstatus).to eq(0)
      expect(File.readlines(File.join(dir, "signals")).map(&:strip)).to eq([ "TERM" ])
    end
  end

  # @spec RAILS-CONTROL-PLANE-054
  it "bounds watchdog recoveries through the existing restart budget" do
    write_worker(blocking_worker_source)
    _stdout, stderr, status = Timeout.timeout(30) { Open3.capture3(heartbeat_watchdog_env, script, chdir: dir) }

    expect(status.exitstatus).to eq(1)
    expect(stderr).to include("stopping automatic recovery")
    expect(File.readlines(File.join(dir, "children")).size).to eq(4)
    expect(File.exist?(readiness)).to be(false)
    File.readlines(File.join(dir, "children")).each do |pid|
      expect { Process.kill(0, Integer(pid)) }.to raise_error(Errno::ESRCH)
    end
  end

  # @spec RAILS-CONTROL-PLANE-041
  it "allows one graceful drain when the supervisor signals the process group" do
    write_worker(<<~RUBY)
      %w[INT TERM].each do |signal|
        trap(signal) do
          File.open("signals", "a") { |f| f.puts signal }
          Thread.new { IO.select(nil, nil, nil, 0.2); exit 0 } if File.readlines("signals").size == 1
        end
      end
      puts Process.pid
      $stdout.flush
      reader, writer = IO.pipe
      reader.read
      writer.close
    RUBY
    with_wrapper do |stdout, _stderr, waiter|
      child = Integer(stdout.gets)
      Process.kill("INT", -waiter.pid)
      expect(waiter.value.exitstatus).to eq(0)
      expect(File.readlines(File.join(dir, "signals")).map(&:strip)).to eq([ "TERM" ])
      expect { Process.kill(0, child) }.to raise_error(Errno::ESRCH)
    end
  end

  # @spec RAILS-CONTROL-PLANE-041
  it "reaps an unresponsive child before completing wrapper shutdown" do
    write_worker(<<~RUBY)
      trap("TERM", "IGNORE")
      puts Process.pid
      $stdout.flush
      reader, writer = IO.pipe
      reader.read
      writer.close
    RUBY
    short_deadline = env.merge("GOOD_JOB_SHUTDOWN_TIMEOUT" => "0", "GOOD_JOB_FORCE_EXIT_BUFFER_SECONDS" => "0")
    with_wrapper(short_deadline) do |stdout, _stderr, waiter|
      child = Integer(stdout.gets)
      Process.kill("TERM", waiter.pid)
      expect(waiter.value.exitstatus).to eq(0)
      expect { Process.kill(0, child) }.to raise_error(Errno::ESRCH)
    end
  end

  def write_worker(source)
    File.write(File.join(dir, "bin/jobs"), 'File.write("worker-pid", Process.pid)' + "\n" + source)
  end

  def heartbeat_watchdog_env(overrides = {})
    env.merge(
      "PAID_GOOD_JOB_HEARTBEAT_WATCHDOG_SECONDS" => "1",
      "PAID_GOOD_JOB_HEARTBEAT_POLL_SECONDS" => "1"
    ).merge(overrides)
  end

  def write_ready_marker
    "File.write(ENV.fetch(\"WORKER_READINESS_FILE\"), '{\"pid\":' + Process.pid.to_s + '}')"
  end

  def stale_then_heartbeating_worker_source
    <<~RUBY
      count = File.exist?("count") ? Integer(File.read("count")) : 0
      File.write("count", count + 1)
      trap("TERM") do
        File.open("signals", "a") { |f| f.puts "TERM" }
        exit 0
      end
      #{write_ready_marker}
      puts Process.pid
      $stdout.flush
      if count.zero?
        reader, writer = IO.pipe
        reader.read
      else
        loop do
          #{write_ready_marker}
          puts "beat"
          $stdout.flush
          sleep 0.1
        end
      end
    RUBY
  end

  def heartbeating_worker_source
    <<~RUBY
      trap("TERM") do
        File.open("signals", "a") { |f| f.puts "TERM" }
        exit 0
      end
      File.open("children", "a") { |f| f.puts Process.pid }
      #{write_ready_marker}
      puts Process.pid
      $stdout.flush
      loop do
        #{write_ready_marker}
        puts "beat"
        $stdout.flush
        sleep 0.1
      end
    RUBY
  end

  def unresponsive_then_heartbeating_worker_source
    <<~RUBY
      count = File.exist?("count") ? Integer(File.read("count")) : 0
      File.write("count", count + 1)
      trap("TERM", "IGNORE")
      #{write_ready_marker}
      puts Process.pid
      $stdout.flush
      if count.zero?
        reader, writer = IO.pipe
        reader.read
      else
        trap("TERM") { exit 0 }
        loop do
          #{write_ready_marker}
          puts "beat"
          $stdout.flush
          sleep 0.1
        end
      end
    RUBY
  end

  def slow_draining_worker_source
    <<~RUBY
      trap("TERM") do
        File.open("signals", "a") { |f| f.puts "TERM" }
        Thread.new { sleep 2; exit 0 }
      end
      #{write_ready_marker}
      File.utime(Time.at(0), Time.at(0), ENV.fetch("WORKER_READINESS_FILE"))
      puts Process.pid
      $stdout.flush
      reader, writer = IO.pipe
      reader.read
    RUBY
  end

  def blocking_worker_source
    <<~RUBY
      File.open("children", "a") { |f| f.puts Process.pid }
      trap("TERM") { exit 0 }
      #{write_ready_marker}
      reader, writer = IO.pipe
      reader.read
    RUBY
  end

  def with_wrapper(environment = env)
    Open3.popen3(environment, script, chdir: dir, pgroup: true) do |stdin, stdout, stderr, waiter|
      Timeout.timeout(12) { yield stdout, stderr, waiter }
    ensure
      stdin.close unless stdin.closed?
      worker_pid_file = File.join(dir, "worker-pid")
      if File.exist?(worker_pid_file)
        begin
          Process.kill("KILL", -Integer(File.read(worker_pid_file)))
        rescue Errno::ESRCH
          nil
        end
      end
      begin
        Process.kill("KILL", -waiter.pid)
      rescue Errno::ESRCH
        nil
      end
    end
  end
end
