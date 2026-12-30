# frozen_string_literal: true

require "rspec"
require "open3"
require_relative "../../support/worker_admission_consumer_helpers"

RSpec.describe Paid::WorkerAdmission do
  include WorkerAdmissionConsumerHelpers

  context "with a Bash updater and disposable worker processes" do
    before { setup_consumer }
    after { cleanup_consumer }

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "aborts at exit without leaking either control pipe to restarted services" do
      start_workers
      finish(run_script(<<~BASH))
        worker_admission_begin #{target_revision}
        reader=$(readlink "/proc/$$/fd/$WORKER_ADMISSION_READ_FD")
        writer=$(readlink "/proc/$$/fd/$WORKER_ADMISSION_WRITE_FD")
        ruby -e '
          descriptors = Dir.children("/proc/self/fd").filter_map do |name|
            File.readlink(File.join("/proc/self/fd", name))
          rescue Errno::ENOENT
            next
          end
          abort "inherited controller pipe" if descriptors.intersect?(ARGV)
        ' "$reader" "$writer"
      BASH
      expect(requests).to be_empty
      expect(journal.fetch("phase")).to eq("aborted")
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "defers legacy workers before publishing any requests" do
      start_workers
      Dir.glob(path("tmp/paid-worker-ready-*")).each do |file|
        marker = JSON.parse(File.read(file))
        File.write(file, JSON.generate(marker.except("admission")))
      end
      finish(run_script("worker_admission_begin #{target_revision}"), expected: 1)
      expect(requests).to be_empty
      expect(workers).to all(be_alive)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "retains post-acknowledgement fences until an explicit recovery abort" do
      start_workers
      finish(run_script("worker_admission_begin #{target_revision}\nWORKER_ADMISSION_STOPPING=1\nexit 7"), expected: 7)
      expect(requests.size).to eq(4)
      finish(run_script("worker_admission_begin #{target_revision} recover"))
      expect(requests).to be_empty
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "refuses a changed supervisor cohort before stop" do
      start_workers
      script = pause_at_acknowledgement("worker_admission_begin #{target_revision}\n#{pause}worker_admission_before_stop") do
        File.write(path("status"), "PROCESS PID STATUS\nworker_poll 999999 running\nworker_agent 999998 running\n")
      end
      finish(script, expected: 1)
      expect(requests).to be_empty
      expect(workers).to all(be_alive)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "waits for the actual original instances to disappear" do
      start_workers
      script = pause_at_acknowledgement(<<~BASH) { stop_workers }
        worker_admission_begin #{target_revision}
        if worker_admission_wait_originals "$(worker_admission_deadline 1 .05)"; then exit 9; fi
        #{pause}
        worker_admission_wait_originals "$(worker_admission_deadline 2 1)"
        WORKER_ADMISSION_STOPPING=1
      BASH
      finish(script)
      expect(requests.size).to eq(4)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "never signals a bystander with a reused PID or foreign parent" do
      start_workers
      worker = workers.first
      identity = { "pid" => worker.pid, "start_ticks" => described_class.start_ticks(worker.pid), "parent" => Process.pid }
      %w[start_ticks parent].each do |field|
        wrong = identity.merge(field => identity.fetch(field) + 1)
        output, errors, status = Open3.capture3(environment, RbConfig.ruby, path("bin/lib/worker_admission_cohort.rb"),
          "--workspace", path('.'), "--reap-controller", JSON.generate(wrong))
        expect(status).to be_success, errors
        expect(JSON.parse(output)).to eq("original_absent" => true, "wait_safe" => false)
        expect(worker).to be_alive
      end
    end

    [ false, true ].product([ false, true ]).each do |before_both, after_both|
      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
      it "keeps all four paths fenced across #{before_both ? 'both' : 'split'} to #{after_both ? 'both' : 'split'} replacement" do
        start_workers(both: before_both)
        replace_workers(both: after_both)
        expect(journal).to include("phase" => "resumed", "update_phase" => "complete")
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "repeats incomplete setup after a stopped recovery before resuming target boots" do
      start_workers
      script = pause_at_acknowledgement(<<~BASH) { stop_workers }
        worker_admission_begin #{target_revision}
        worker_admission_before_stop
        #{pause}
        worker_admission_checkpoint stopped
        worker_admission_checkpoint setup
        exit 7
      BASH
      finish(script, expected: 7)
      recovery = pause_at_acknowledgement(<<~BASH) { start_workers(target_revision) }
        worker_admission_begin #{target_revision} recover stopped
        test "$(worker_admission_recovery_cohort)" = stopped
        #{pause}
        worker_admission_checkpoint setup
        worker_admission_checkpoint starting
        worker_admission_resume #{target_revision}
      BASH
      finish(recovery)
      expect(requests).to be_empty
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "does not stop or create another generation when recovery is already complete" do
      start_workers
      replace_workers
      generation = journal.fetch("generation")
      finish(run_script(<<~BASH))
        worker_admission_begin #{target_revision} recover
        test "$WORKER_ADMISSION_ALREADY_COMPLETE" = 1
        if worker_admission_before_stop; then exit 9; fi
        worker_admission_resume #{target_revision}
      BASH
      expect(journal).to include("generation" => generation, "phase" => "resumed")
      expect(requests).to be_empty
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "refuses ordinary recovery without a recorded generation before Git or supervisor calls" do
      start_workers
      finish(run_script("", updater: true), expected: 1)
      expect(File.read(path("log/dev-update/dev-update.log"))).to include("valid recorded admission generation")
      expect(workers).to all(be_alive)
      expect(File).not_to exist(path("git-calls"))
      expect(File).not_to exist(path("overmind-calls"))
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "verifies completed recovery without pulling, setting up or stopping services" do
      start_workers
      replace_workers
      generation = journal.fetch("generation")
      FileUtils.rm_f(path("overmind-calls"))
      finish(run_script("", updater: true))
      expect(journal).to include("generation" => generation, "phase" => "resumed")
      expect(File.readlines(path("git-calls"), chomp: true)).to eq([ "rev-parse HEAD" ])
      expect(File.readlines(path("overmind-calls"), chomp: true)).to all(eq("status"))
      expect(File).not_to exist(path("setup-ran"))
    end
  end

  context "with a standalone drain budget" do
    def deadline(count = nil, interval = nil)
      environment = { "DEV_UPDATE_WORKER_DRAIN_POLL_COUNT" => count, "DEV_UPDATE_OVERMIND_POLL_INTERVAL" => interval }
      code = <<~BASH
        set -euo pipefail
        APP_ROOT="$PWD"
        source bin/lib/dev_worker_admission.sh
        worker_admission_discover() { return 1; }
        worker_admission_begin target || true
        ruby -e 'puts Float(ARGV.fetch(0)) - Process.clock_gettime(Process::CLOCK_MONOTONIC)' "$WORKER_ADMISSION_DEADLINE"
      BASH
      Open3.capture3(environment, "timeout", "5s", "bash", "-c", code, chdir: WorkerAdmissionConsumerHelpers::SOURCE)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006 TEMPORAL-ORCHESTRATION-021
    it "defaults to a 45-minute drain budget" do
      output, errors, status = deadline
      expect(status).to be_success, errors
      expect(Float(output)).to be_between(2698, 2700)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006 TEMPORAL-ORCHESTRATION-021
    it "honors the configured count and fractional poll interval" do
      output, errors, status = deadline("2", "0.5")
      expect(status).to be_success, errors
      expect(Float(output)).to be_between(0, 1)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006 TEMPORAL-ORCHESTRATION-021
    it "rejects nonpositive, nonfinite and excessive budgets" do
      [ %w[0 1], %w[-1 1], %w[1 nan], %w[2 0], %w[3601 1] ].each do |count, interval|
        _, errors, status = deadline(count, interval)
        expect(status).not_to be_success
        expect(errors).to match(/Invalid worker budget|Worker drain budget/)
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    it "surfaces the deferred acknowledgement reason" do
      code = <<~BASH
        source bin/lib/dev_worker_admission.sh
        worker_admission_status '{"status":"deferred","reason":"active work has not finished"}' acknowledged
      BASH
      _, errors, status = Open3.capture3("bash", "-c", code, chdir: WorkerAdmissionConsumerHelpers::SOURCE)
      expect(status).not_to be_success
      expect(errors).to include("active work has not finished")
    end
  end
end
