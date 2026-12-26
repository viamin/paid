# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "timeout"
require_relative "../../../lib/paid/good_job_worker"

RSpec.describe Paid::GoodJobWorker do
  # @spec RAILS-CONTROL-PLANE-030
  describe Paid::GoodJobWorker::HealthMonitor do
    let(:now) { Time.utc(2026, 11, 23, 8, 5, 0) }
    let(:process) do
      { updated_at: now - 10, schedulers: [ { queues: "default", active_threads: 0,
        available_threads: 1, runnable_jobs: 0, total_executions_count: 0 } ] }
    end
    let(:snapshot) { { process:, runnable_jobs: 0 } }

    it "keeps a fresh idle worker healthy" do
      monitor = described_class.new(now: -> { now })

      expect(monitor.observe(snapshot)).to be_healthy
    end

    it "degrades when the GoodJob heartbeat is stale" do
      monitor = described_class.new(now: -> { now }, heartbeat_timeout: 30)

      result = monitor.observe(snapshot.merge(process: process.merge(updated_at: now - 31)))

      expect(result).to be_degraded
      expect(result.reason).to eq(:stale_process_heartbeat)
    end

    it "does not mistake a legitimately long-running fully occupied worker for stalled progress" do
      monitor = described_class.new(now: -> { now }, progress_timeout: 30)
      occupied = snapshot.merge(process: process.merge(schedulers: [ { active_threads: 1, available_threads: 0,
        runnable_jobs: 1, active_executions: 1 } ]), runnable_jobs: 1)

      expect(monitor.observe(occupied)).to be_healthy
      expect(monitor.observe(occupied, now: now + 60)).to be_healthy
    end

    it "degrades boundedly when an occupied pool has waiting work but no active execution owner" do
      monitor = described_class.new(now: -> { now }, progress_timeout: 30)
      unowned = snapshot.merge(process: process.merge(schedulers: [ { active_threads: 1, available_threads: 0,
        runnable_jobs: 1, active_executions: 0 } ]), runnable_jobs: 1)

      expect(monitor.observe(unowned)).to be_healthy
      expect(monitor.observe(unowned, now: now + 31)).to have_attributes(
        degraded?: true,
        reason: :stalled_unowned_queue_progress
      )
    end

    it "degrades boundedly when runnable work waits with an available scheduler thread" do
      monitor = described_class.new(now: -> { now }, progress_timeout: 30)
      blocked = snapshot.merge(process: process.merge(schedulers: [ process[:schedulers].first.merge(runnable_jobs: 1) ]), runnable_jobs: 1)

      expect(monitor.observe(blocked)).to be_healthy
      result = monitor.observe(blocked, now: now + 31)

      expect(result).to be_degraded
      expect(result.reason).to eq(:stalled_queue_progress)
    end

    it "treats a GoodJob dispatch as progress before the execution completes" do
      monitor = described_class.new(now: -> { now }, progress_timeout: 30)
      waiting = process[:schedulers].first.merge(runnable_jobs: 1, execution_at: now - 60)
      before = snapshot.merge(process: process.merge(schedulers: [ waiting ]), runnable_jobs: 1)
      after_dispatch = before.merge(process: process.merge(schedulers: [ waiting.merge(execution_at: now + 15) ]))

      expect(monitor.observe(before)).to be_healthy
      expect(monitor.observe(after_dispatch, now: now + 31)).to be_healthy
      expect(monitor.observe(after_dispatch, now: now + 62)).to have_attributes(
        degraded?: true,
        reason: :stalled_queue_progress
      )
    end

    it "keeps mixed scheduler pools healthy when only an occupied pool has waiting work" do
      monitor = described_class.new(now: -> { now }, progress_timeout: 30)
      occupied = { queues: "shadow_evaluation", active_threads: 1, available_threads: 0,
        runnable_jobs: 1, active_executions: 1 }
      mixed = snapshot.merge(process: process.merge(schedulers: [ occupied, process[:schedulers].first ]), runnable_jobs: 1)

      expect(monitor.observe(mixed)).to be_healthy
      expect(monitor.observe(mixed, now: now + 31)).to be_healthy
    end

    it "keeps scheduler pools healthy when queued work is excluded from every pool" do
      monitor = described_class.new(now: -> { now }, progress_timeout: 30)
      excluded = snapshot.merge(runnable_jobs: 1)

      expect(monitor.observe(excluded)).to be_healthy
      expect(monitor.observe(excluded, now: now + 31)).to be_healthy
    end

    it "does not let progress in another scheduler pool hide a stalled eligible pool" do
      monitor = described_class.new(now: -> { now }, progress_timeout: 30)
      blocked = process[:schedulers].first.merge(runnable_jobs: 1)
      other = blocked.merge(queues: "maintenance", total_executions_count: 1)
      before = snapshot.merge(process: process.merge(schedulers: [ blocked, other ]), runnable_jobs: 2, progress_count: 1)
      after = before.merge(process: process.merge(schedulers: [ blocked, other.merge(total_executions_count: 2) ]), progress_count: 2)

      expect(monitor.observe(before)).to be_healthy
      expect(monitor.observe(after, now: now + 31)).to have_attributes(degraded?: true, reason: :stalled_queue_progress)
    end

    it "starts a fresh scheduler pool progress window after waiting work disappears" do
      monitor = described_class.new(now: -> { now }, progress_timeout: 30)
      blocked = snapshot.merge(process: process.merge(schedulers: [ process[:schedulers].first.merge(runnable_jobs: 1) ]), runnable_jobs: 1)

      expect(monitor.observe(blocked)).to be_healthy
      expect(monitor.observe(snapshot, now: now + 20)).to be_healthy
      expect(monitor.observe(blocked, now: now + 60)).to be_healthy
    end

    it "degrades when process visibility is unavailable" do
      monitor = described_class.new(now: -> { now }, heartbeat_timeout: 30)
      unavailable = snapshot.merge(process: nil)

      expect(monitor.observe(unavailable)).to be_healthy
      expect(monitor.observe(unavailable, now: now + 31)).to have_attributes(degraded?: true, reason: :missing_process_heartbeat)
    end
  end

  # @spec RAILS-CONTROL-PLANE-030
  describe Paid::GoodJobWorker::RecoveryCoordinator do
    it "withdraws readiness and starts one graceful shutdown without changing job ownership" do
      events = []
      readiness = Object.new.tap do |object|
        object.define_singleton_method(:mark_not_ready!) { events << :not_ready }
      end
      coordinator = described_class.new(readiness:, shutdown: -> { events << :graceful_shutdown })

      expect(coordinator.recover).to be(true)
      expect(coordinator.recover).to be(false)
      expect(events).to eq(%i[not_ready graceful_shutdown])
    end
  end

  # @spec RAILS-CONTROL-PLANE-041
  describe "confirmed GoodJob recovery" do
    let(:events) { [] }
    let(:readiness) do
      recorded_events = events
      Object.new.tap do |object|
        object.define_singleton_method(:mark_not_ready!) { recorded_events << :not_ready }
        object.define_singleton_method(:mark_ready!) { recorded_events << :ready }
      end
    end
    let(:coordinator) do
      Paid::GoodJobWorker::RecoveryCoordinator.new(readiness:, confirmation_window: 30,
        shutdown: -> { events << :shutdown })
    end
    let(:degraded) { Paid::GoodJobWorker::HealthMonitor::Result.new(status: :degraded,
      reason: :stale_process_heartbeat, observed_at: Time.now, runnable_jobs: 1) }
    let(:healthy) { degraded.with(status: :healthy, reason: :healthy) }

    it "withdraws readiness immediately but waits for sustained degradation" do
      expect(coordinator.observe(degraded, now: 0)).to be(false)
      expect(events).to eq([ :not_ready ])
      expect(coordinator.observe(degraded, now: 29)).to be(false)
      expect(coordinator.observe(degraded, now: 30)).to be(true)
      expect(coordinator.observe(degraded, now: 90)).to be(false)
      expect(events.count(:shutdown)).to eq(1)
    end

    it "restores readiness on actual recovery and resets confirmation" do
      coordinator.observe(degraded, now: 0)
      coordinator.observe(healthy, now: 29)
      expect(events).to eq(%i[not_ready ready])
      expect(coordinator.observe(degraded, now: 31)).to be(false)
      expect(coordinator.observe(degraded, now: 60)).to be(false)
      expect(events).not_to include(:shutdown)
    end

    it "retains immediate recovery when no confirmation window is configured" do
      immediate = Paid::GoodJobWorker::RecoveryCoordinator.new(readiness:,
        shutdown: -> { events << :shutdown })

      expect(immediate.observe(degraded, now: 0)).to be(true)
      expect(events.last).to eq(:shutdown)
    end

    it "never restores readiness after starting a shutdown" do
      coordinator.observe(degraded, now: 0)
      coordinator.observe(degraded, now: 30)
      coordinator.observe(healthy, now: 31)
      expect(events).not_to include(:ready)
    end
  end

  describe ".min_required_db_pool" do
    it "adds the capsule overhead to the configured thread count" do
      expect(described_class.min_required_db_pool(max_threads: 11)).to eq(11 + described_class::DB_POOL_OVERHEAD)
    end

    it "scales with the thread count" do
      expect(described_class.min_required_db_pool(max_threads: 1)).to eq(1 + described_class::DB_POOL_OVERHEAD)
      expect(described_class.min_required_db_pool(max_threads: 30)).to eq(30 + described_class::DB_POOL_OVERHEAD)
    end
  end

  describe ".force_exit_buffer" do
    it "defaults to the documented constant" do
      expect(described_class.force_exit_buffer({})).to eq(described_class::DEFAULT_FORCE_EXIT_BUFFER)
    end

    it "honours GOOD_JOB_FORCE_EXIT_BUFFER_SECONDS" do
      env = { "GOOD_JOB_FORCE_EXIT_BUFFER_SECONDS" => "7" }
      expect(described_class.force_exit_buffer(env)).to eq(7)
    end

    it "falls back to the default when the override is not parseable" do
      env = { "GOOD_JOB_FORCE_EXIT_BUFFER_SECONDS" => "soon" }
      expect(described_class.force_exit_buffer(env)).to eq(described_class::DEFAULT_FORCE_EXIT_BUFFER)
    end
  end

  describe ".forced_exit_timeout" do
    it "sums the graceful window and the force-exit buffer" do
      result = described_class.forced_exit_timeout(shutdown_timeout: 25, force_exit_buffer: 10)
      expect(result).to eq(35)
    end
  end

  describe Paid::GoodJobWorker::ShutdownCoordinator do
    let(:signal_worker_source) do
      <<~RUBY
        require #{File.expand_path("../../../lib/paid/good_job_worker", __dir__).inspect}
        coordinator = Paid::GoodJobWorker::ShutdownCoordinator.new
        coordinator.install_signal_handlers do |action, signal|
          Mutex.new.synchronize { puts "\#{action}:\#{signal}"; $stdout.flush }
        end
        puts "ready"
        $stdout.flush
        STDIN.read
      RUBY
    end

    it "dispatches signals outside trap context" do # @spec RAILS-CONTROL-PLANE-032
      Open3.popen3(RbConfig.ruby, "-e", signal_worker_source) do |stdin, stdout, stderr, waiter|
        Timeout.timeout(5) do
          expect(stdout.gets).to eq("ready\n")
          Process.kill("TERM", waiter.pid)
          expect(stdout.gets).to eq("graceful:TERM\n")
          Process.kill("INT", waiter.pid)
          expect(stdout.gets).to eq("force_exit:INT\n")
          stdin.close
          expect(waiter.value.success?).to be(true), stderr.read
        end
      ensure
        stdin.close unless stdin.closed?
        Process.kill("KILL", waiter.pid) if waiter.alive?
      end
    end

    it "requests graceful shutdown on the first trigger" do
      coordinator = described_class.new

      expect(coordinator.trigger).to eq(:graceful)
      expect(coordinator).to be_shutdown_started
    end

    it "forces an exit on every subsequent trigger" do
      coordinator = described_class.new
      coordinator.trigger

      expect(coordinator.trigger).to eq(:force_exit)
      expect(coordinator.trigger).to eq(:force_exit)
    end

    it "is thread-safe under concurrent triggers" do
      coordinator = described_class.new
      triggers = Array.new(20) { Thread.new { coordinator.trigger } }.map(&:value)

      expect(triggers.count(:graceful)).to eq(1)
      expect(triggers.count(:force_exit)).to eq(19)
    end
  end
end
