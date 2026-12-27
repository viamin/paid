# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "rbconfig"
require_relative "../../bin/lib/worker_admission_drain"

module WorkerAdmissionConsumerHelpers
  SOURCE = File.expand_path("../..", __dir__)
  ORIGINAL = "a" * 40
  TARGET = "b" * 40
  HEADER = <<~BASH
    set -euo pipefail
    APP_ROOT="$PWD"
    log() { printf '%s\\n' "$*" >&2; }
    dev_supervisor_run_overmind() { "$@"; }
    source bin/lib/dev_worker_admission.sh
    trap worker_admission_cleanup EXIT
  BASH
  PAUSE = <<~BASH
    touch ready
    for i in $(seq 1 750); do [ ! -f go ] || break; sleep .02; done
    test -f go
  BASH

  def setup_consumer
    @root = Dir.mktmpdir("admission-consumer")
    @workers = []
    @scripts = []
    FileUtils.mkdir_p([ path("bin/lib"), path("lib/paid"), path("tmp") ])
    %w[bin/dev-update bin/lib/worker_admission.rb bin/lib/worker_admission_drain.rb bin/lib/worker_admission_cohort.rb
       bin/lib/worker_admission_pidfd.rb bin/lib/dev_worker_admission.sh bin/lib/dev_supervisor.sh
       lib/paid/worker_admission.rb lib/paid/temporal_worker_config.rb].each do |file|
      FileUtils.cp(File.join(SOURCE, file), path(file))
    end
    File.write(path("bin/temporal_worker"), <<~'RUBY')
      require_relative "../lib/paid/worker_admission"
      require "json"
      mode = ARGV.fetch(0).delete_prefix("--mode=")
      roles = mode == "both" ? %w[poll agent] : [mode]
      profile = Paid::WorkerAdmission::PROFILE_FIELDS.to_h { |key| [key, 1] }
      revision = ENV.fetch("FIXTURE_REVISION")
      admission = Paid::WorkerAdmission.boot_identity(workspace: Dir.pwd, revision:, profiles: roles.to_h { |role| [role, profile] })
      marker = File.join(ENV.fetch("TMPDIR"), "paid-worker-ready-temporal_worker-#{mode}")
      File.write(marker, JSON.generate(pid: Process.pid, revision:, admission:))
      $stdout.sync = true
      puts Process.pid
      sleep 90
    RUBY
    executable("overmind", 'echo "$1" >> overmind-calls; cat "$FIXTURE_STATUS"')
    executable("git", "echo \"$*\" >> git-calls; test \"$*\" = 'rev-parse HEAD' && echo #{TARGET}")
  end

  def path(name) = File.join(@root, name)
  def workers = @workers
  def target_revision = TARGET
  def pause = PAUSE
  def requests = Dir.glob(path("tmp/*.admission.request"))
  def journal = Paid::WorkerAdmission.read_json(path("tmp/worker-admission.json"))
  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def executable(name, body)
    File.write(path("bin/#{name}"), "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path("bin/#{name}"))
  end

  def environment
    { "TMPDIR" => path("tmp"), "FIXTURE_STATUS" => path("status"), "PATH" => "#{path('bin')}:#{ENV.fetch('PATH')}",
      "RUBYOPT" => nil, "RUBYLIB" => nil, "BUNDLE_GEMFILE" => nil, "BUNDLE_BIN_PATH" => nil }
  end

  def start_workers(revision = ORIGINAL, both: false)
    modes = both ? %w[both] : %w[poll agent]
    rows = modes.map do |mode|
      IO.pipe do |reader, writer|
        env = environment.merge("FIXTURE_REVISION" => revision, "TEMPORAL_WORKER_MODE" => mode)
        pid = Process.spawn(env, RbConfig.ruby, "bin/temporal_worker", "--mode=#{mode}", chdir: @root, out: writer)
        @workers << Process.detach(pid)
        writer.close
        raise "worker did not publish its marker" unless IO.select([ reader ], nil, nil, 5) && Integer(reader.gets) == pid

        "worker_#{mode == 'both' ? 'poll' : mode} #{pid} running"
      end
    end
    File.write(path("status"), ([ "PROCESS PID STATUS" ] + rows).join("\n") + "\n")
  end

  def stop_workers
    @workers.each { |worker| terminate(worker) }
    @workers.clear
    File.write(path("status"), "PROCESS PID STATUS\n")
  end

  def terminate(process)
    return unless process.alive?

    Process.kill("TERM", process.pid)
    raise "fixture failed to stop" unless process.join(3)
  rescue Errno::ESRCH
    process.join(3)
  end

  def cleanup_consumer
    @scripts.each { |script| terminate(script) }
    stop_workers
    FileUtils.remove_entry(@root)
  end

  def run_script(code, updater: false)
    args = updater ? [ "bin/dev-update", "--recover" ] : [ "-c", HEADER + code ]
    log = path("script-#{@scripts.size}.log")
    pid = Process.spawn(environment, "bash", *args, chdir: @root, out: log, err: [ :child, :out ])
    @scripts << Process.detach(pid)
    @scripts.last
  end

  def finish(script, expected: 0)
    log = path("script-#{@scripts.index(script)}.log")
    raise "Bash caller timed out: #{File.read(log)}" unless script.join(30)

    expect(script.value.exitstatus).to eq(expected), File.read(log)
  end

  def pause_at_acknowledgement(code)
    FileUtils.rm_f([ path("ready"), path("go") ])
    script = run_script(code)
    deadline = monotonic + 15
    until File.exist?(path("ready"))
      raise "Bash caller did not acknowledge: #{File.read(path("script-#{@scripts.size - 1}.log"))}" if !script.alive? || monotonic >= deadline

      sleep 0.01
    end
    yield
    FileUtils.touch(path("go"))
    script
  end

  def replace_workers(both: false)
    script = pause_at_acknowledgement(<<~BASH) do
      worker_admission_begin #{TARGET}
      worker_admission_before_stop
      #{PAUSE}
      worker_admission_checkpoint stopped
      worker_admission_checkpoint setup
      worker_admission_checkpoint starting
      worker_admission_resume #{TARGET}
    BASH
      expected = [ "", "-agent", "-poll", "-both" ].map { |suffix| path("tmp/paid-worker-ready-temporal_worker#{suffix}.admission.request") }
      expect(requests).to match_array(expected)
      stop_workers
      start_workers(TARGET, both:)
      expect(requests).to match_array(expected)
    end
    finish(script)
    expect(requests).to be_empty
  end
end
