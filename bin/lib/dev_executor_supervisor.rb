# frozen_string_literal: true

require_relative "dev_executor_primary"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016 DEVELOPMENT-ENVIRONMENT-UPDATE-017
  class DevExecutorSupervisor < DevWorkerSupervisor
    include DevExecutorPrimary
    include WorkerAdmission::RollingWorkerIdentity

    RUNTIME = %w[dev dev-web dev-good-job-worker jobs temporal_worker dev-temporal-worker overmind].freeze

    def operating_snapshot
      state = metadata(File.join(@workspace, "tmp/dev-worker-generations/current.json"))
      unless state["phase"] == "active" && state["local_snapshot"] == true
        raise Error, "an active local snapshot must own this transition"
      end

      workers = snapshot(WorkerAdmission::RollingWorkerHandoff.readiness_paths(state.fetch("new_readiness")))
      verify_coverage(workers.values)
      workers.each_value do |worker|
        check_source(worker, monotonic + 5)
        unless worker["workspace"] == state["source"] && worker["revision"] == state["target"]
          raise Error, "active snapshot ownership disagrees with its workers"
        end
      end
      [ workers, primary_processes ]
    end

    def runtime_present?(workspace)
      deadline = observation_deadline
      Dir.each_child(@proc_root) do |name|
        next unless name.match?(/\A[1-9]\d*\z/)
        raise Error, "runtime observation exceeded its bound" if monotonic >= deadline

        directory = File.join(@proc_root, name)
        args = arguments(directory)
        next unless args.any? { |arg| RUNTIME.include?(File.basename(arg)) } || (args.include?("bin/rails") && args.include?("server"))
        return true if File.realpath(File.join(directory, "cwd")) == workspace
      rescue Errno::ENOENT, Errno::ESRCH
        next
      end
      false
    end

    def verify_absence(state)
      state.fetch("primary_processes").each_value do |identity|
        pid = identity.fetch("pid")
        if WorkerAdmission.start_ticks(pid, @proc_root) == identity.fetch("start_ticks")
          raise Error, "old primary services remain alive"
        end
      rescue Errno::ENOENT, Errno::ESRCH
        next
      end
      workers = state.fetch("old").values
      raise Error, "old worker instances remain alive" if workers.any? { |worker| live?(worker) }

      verify_coverage(workers)
      raise Error, "old primary runtime remains alive" if runtime_present?(@workspace)

      true
    end

    def verify_target(state)
      workers = snapshot(WorkerAdmission::RollingWorkerHandoff.readiness_paths(state.fetch("readiness")))
      old = state.fetch("old")
      check_services(old, workers)
      verify_coverage(workers.values)
      workers.each do |role, worker|
        check_source(worker, monotonic + 5)
        unless worker["workspace"] == state["target"] && worker["revision"] == state["revision"] &&
            worker.slice("profiles", "slot_pool") == old.fetch(role).slice("profiles", "slot_pool")
          raise Error, "executor source, service or capacity changed"
        end
        verify_pin(worker.fetch("pid"), state)
      end
      target_services(state, workers)
    end

    def target_services(state, workers)
      target = state.fetch("target")
      status = overmind_status(target, File.join(target, ".overmind.sock"))
      raise Error, "primary supervisor ownership is unavailable" unless status

      rows = executor_rows(status)
      roles = bounded_bytes(File.join(target, "Procfile.dev"), LIMIT).lines.filter_map { |line| line[/\A([A-Za-z0-9_-]+):/, 1] }
      unless rows.keys.sort == roles.sort && rows.values.all? { |row| row["status"] == "running" }
        raise Error, "complete executor supervisor is not healthy"
      end
      records = process_snapshot(observation_deadline)
      rows.each_value do |row|
        pid = row.fetch("pid")
        unless records.key?(pid) && File.realpath(File.join(@proc_root, pid.to_s, "cwd")) == target
          raise Error, "supervisor process identity changed"
        end
      end
      verify_worker_ownership(target, rows, records, workers)
      jobs = metadata(File.join(state.fetch("readiness"), "paid-worker-ready-jobs"))
      pid = jobs.fetch("pid")
      unless jobs["revision"] == state["revision"] && records.key?(pid)
        raise Error, "loaded GoodJob identity is unavailable"
      end
      unless WorkerAdmission.descends_from?(pid, rows.fetch("jobs").fetch("pid"), records)
        raise Error, "executor service does not belong to its supervisor role"
      end
      verify_pin(pid, state, records)
      web = web_owner(rows.fetch("web").fetch("pid"), state, records)
      supervisor = detached_supervisor(target)
      # Recheck the exact instances after the health request and socket probe.
      workers.each_value { |worker| verify_start_ticks(worker.fetch("pid"), worker.fetch("process_start_ticks")) }
      { "workers" => workers, "jobs" => identity(pid, records), "web" => identity(web, records), "supervisor" => supervisor }
    end

    def verify_supervisor_socket(path, pid)
      with_supervisor_socket(path, 5) do |socket|
        peer, user, = socket.getsockopt(Socket::SOL_SOCKET, Socket::SO_PEERCRED).to_s.unpack("i!3")
        raise Error, "supervisor socket belongs to another process" unless peer == pid && user == Process.uid
      end
    end

    private

    def verify_worker_ownership(target, rows, records, workers)
      supervisors = WorkerAdmission::Drain::ROLES.to_h do |role|
        row = rows["worker_#{role}"]
        raise Error, "missing Temporal supervisor role" unless row

        [ role, identity(row.fetch("pid"), records) ]
      end
      actual = WorkerAdmission.supervisor_cohort(target, supervisors, records)
      expected = workers.transform_values do |worker|
        { "pid" => worker.fetch("pid"), "start_ticks" => worker.fetch("process_start_ticks") }
      end
      raise Error, "supervised Temporal worker identity changed" unless actual == expected
    end

    def identity(pid, records)
      ticks = records.fetch(pid).fetch("start_ticks")
      verify_start_ticks(pid, ticks)
      { "pid" => pid, "start_ticks" => ticks }
    end

    def verify_start_ticks(pid, ticks)
      return if WorkerAdmission.start_ticks(pid, @proc_root) == ticks

      raise Error, "executor process identity changed"
    rescue Errno::ENOENT, Errno::ESRCH
      raise Error, "executor process identity changed"
    end

    def executable(directory)
      File.basename(File.realpath(File.join(directory, "exe")))
    end

    def executor_rows(status)
      supervisor_rows(status).to_h do |name, (pid, state)|
        raise Error, "unknown supervisor process row" unless name.match?(/\A[A-Za-z0-9_-]+\z/)

        [ name, { "pid" => pid, "status" => state } ]
      end
    end

    def overmind_status(workspace, socket)
      output, status = Open3.capture2(@environment.to_h, "timeout", "--kill-after=1s", "5s", "overmind", "status", "--socket", socket,
        chdir: workspace, err: File::NULL)
      output if status.success?
    rescue SystemCallError
      nil
    end

    def verify_pin(pid, state, records = nil)
      directory = File.join(@proc_root, pid.to_s)
      before = process_stat(directory)
      if records && before != records.fetch(pid).slice("parent", "start_ticks")
        raise Error, "executor process identity changed"
      end
      pins = bounded_bytes(File.join(directory, "environ")).split("\0").select { |value| value.start_with?("PAID_EXECUTOR_REVISION=") }
      unless pins == [ "PAID_EXECUTOR_REVISION=#{state.fetch("revision")}" ] &&
          File.realpath(File.join(directory, "cwd")) == state.fetch("target") && process_stat(directory) == before
        raise Error, "actual executor source or assertion disagrees"
      end
    end

    def web_owner(ancestor, state, records)
      owners = records.keys.select do |pid|
        next false unless WorkerAdmission.descends_from?(pid, ancestor, records)

        verify_web_pin(pid, state, records)
        verify_target_health(pid)
        true
      rescue Errno::ENOENT, Errno::ESRCH, Error
        false
      end
      raise Error, "executor web process ownership is unknown" unless owners.one?

      owners.first
    end

    def verify_web_pin(pid, state, records)
      verify_pin(pid, state, records)
    rescue Error
      # Puma can erase the environment when rewriting the process title.
      directory = File.join(@proc_root, pid.to_s)
      if bounded_bytes(File.join(directory, "environ")).include?("=")
        raise Error, "web environment has no matching executor assertion"
      end
      parent = records.fetch(pid).fetch("parent")
      launcher = File.join(@proc_root, parent.to_s)
      args = arguments(launcher)
      unless args.size == 2 && File.basename(args.first) == "bash" && args.last == "bin/dev-web" &&
          executable(launcher) == "bash" && executable(directory).match?(/\Aruby(?:\d+(?:\.\d+)*)?\z/) &&
          File.realpath(File.join(directory, "cwd")) == state.fetch("target") &&
          [ directory, launcher ].all? { |path| File.stat(path).uid == Process.uid }
        raise Error, "web launch provenance is unavailable"
      end
      verify_pin(parent, state)
      [ parent, pid ].each do |id|
        unless process_record(File.join(@proc_root, id.to_s)) == records.fetch(id)
          raise Error, "web launch identity changed"
        end
      end
    end

    def verify_target_health(pid)
      verify_listeners(pid)
      Net::HTTP.start("127.0.0.1", 3000, nil, open_timeout: 5, read_timeout: 5, max_retries: 0) do |http|
        http.request(Net::HTTP::Get.new("/up")) do |response|
          raise Error, "executor web health failed" unless response.code == "200"
        end
      end
    end

    def detached_supervisor(target)
      matches = []
      each_owned_process do |directory|
        args = arguments(directory)
        next unless args[1] == "start" && File.basename(args.first) == "overmind"
        next unless File.realpath(File.join(directory, "cwd")) == target

        pid = File.basename(directory).to_i
        session = Process.getsid(pid)
        raise Error, "executor supervisor is not detached" if session == Process.getsid(0)

        matches << { "pid" => pid, "start_ticks" => process_stat(directory).fetch("start_ticks"), "session" => session }
      end
      raise Error, "detached executor supervisor identity is unavailable" unless matches.one?

      supervisor = matches.first
      verify_supervisor_socket(File.join(target, ".overmind.sock"), supervisor.fetch("pid"))
      verify_start_ticks(supervisor.fetch("pid"), supervisor.fetch("start_ticks"))
      supervisor
    end
  end
end
