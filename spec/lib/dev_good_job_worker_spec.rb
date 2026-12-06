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
