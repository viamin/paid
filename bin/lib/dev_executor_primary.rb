# frozen_string_literal: true

require_relative "dev_worker_launch"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016
  module DevExecutorPrimary
    Error = WorkerAdmission::AdmissionError
    LIMIT = WorkerAdmission::Cohort::LIMIT
    PANE_FORMAT = '#{session_name}	#{window_name}	#{pane_id}	#{pane_pid}	#{pane_dead}	#{pane_current_path}	owned-pane'

    def primary_processes
      rows = primary_rows
      parents = rows.values.select { |row| row["status"] == "running" }.map { |row| row.fetch("pid") }
      owners = rows.values.filter_map { |row| row["supervisor"] }.uniq
      records = process_snapshot(observation_deadline)
      rows.each_value do |row|
        next unless row["status"] == "running" && row["supervisor"]

        observed = records.fetch(row.fetch("pid"), {})
        unless observed["start_ticks"] == row["start_ticks"] && observed["parent"] == row["supervisor"]["pid"]
          raise Error, "orphan primary pane changed"
        end
      end
      owners.each do |owner|
        verify_owner(owner, records)
        parents << owner.fetch("pid")
        parents.concat([ owner["controller"], owner["client"] ].compact.map { |identity| identity.fetch("pid") })
      end
      unless %w[web jobs].all? { |role| rows.dig(role, "status") == "running" } && parents.all? { |pid| records.key?(pid) }
        raise Error, "primary supervisor ownership is unavailable"
      end
      captured = capture_descendants(parents, records)
      owners.each { |owner| captured.fetch(owner.fetch("pid").to_s)["supervisor"] = owner }
      captured
    end

    private

    def capture_descendants(parents, records)
      children = records.keys.group_by { |pid| records.fetch(pid).fetch("parent") }
      captured = {}
      pending = parents.dup
      until pending.empty?
        pid = pending.pop
        next if captured.key?(pid.to_s)

        captured[pid.to_s] = { "pid" => pid, "start_ticks" => records.fetch(pid).fetch("start_ticks") }
        pending.concat(children.fetch(pid, []))
      end
      captured
    end

    def primary_rows
      status = overmind_status(@workspace, primary_socket)
      return executor_rows(status) if status
      raise Error, "primary supervisor ownership is unavailable" unless primary_socket_absent?

      controller = recorded_primary_controller
      workspace = controller ? controller.fetch("workspace") : @workspace
      orphan_rows(workspace, controller)
    end

    def recorded_primary_controller
      directory = File.join(@workspace, "tmp/dev-worker-generations")
      state = WorkerAdmission.read_json(File.join(directory, "current.json"), private_file: true)
      return unless state["phase"] == "active" && state["local_snapshot"] == true && File.directory?(state.fetch("source"))

      generation = File.realpath(state.fetch("new_readiness"))
      source = File.realpath(state.fetch("source"))
      unless source == File.join(generation, "source") && generation.start_with?("#{directory}/")
        raise Error, "recorded primary source is unavailable"
      end

      procfile = File.join(generation, "Procfile.primary")
      candidates = recorded_controllers(source, procfile)
      return if candidates.empty?

      info = File.lstat(procfile)
      unless candidates.one? && info.file? && info.uid == Process.uid && (info.mode & 0o022).zero? && info.size.between?(1, LIMIT)
        raise Error, "recorded primary controller is ambiguous"
      end
      controller = candidates.first
      verify_kernel_socket(controller.fetch("pid"))
      client = tmux_client(controller.fetch("pid"), source)
      controller.merge("workspace" => source, "procfile" => procfile, "client" => client, "socket_label" => client.fetch("socket_label"))
    end

    def recorded_controllers(source, procfile)
      generation = File.dirname(procfile)
      options = [ "--root", source, "--procfile", procfile, "--socket", primary_socket ]
      fixed = DevWorkerLaunch::SUPERVISOR_ARGUMENTS
      primary = [ [ "start", *options ], [ "start", *fixed, *options ] ]
      sdk_socket = File.join(generation, "overmind.sock")
      sdk = %w[Procfile Procfile.startup].map do |name|
        [ "start", *fixed, "--root", source, "--procfile", File.join(generation, name), "--socket", sdk_socket ]
      end

      candidates = []
      each_owned_process do |directory|
        next unless bounded_bytes(File.join(directory, "comm"), 256).strip == "overmind"

        raw = bounded_bytes(File.join(directory, "cmdline"))
        args = raw.split("\0").reject(&:empty?)
        cwd = File.realpath(File.join(directory, "cwd"))
        next unless [ source, @workspace ].include?(cwd) || args.include?(primary_socket)

        unless executable(directory) == "overmind" && args[1] == "start"
          raise Error, "recorded primary controller identity is unavailable"
        end
        pid = File.basename(directory).to_i
        if cwd == source && sdk.include?(args.drop(1))
          verify_supervisor_socket(sdk_socket, pid)
          next
        end
        raise Error, "unknown live primary controller" unless cwd == source && primary.include?(args.drop(1))

        candidates << command_identity(pid, raw)
      end
      candidates
    end

    def verify_kernel_socket(pid)
      sockets = bounded_bytes(File.join(@proc_root, "net/unix"), 1_048_576).lines.filter_map do |line|
        fields = line.chomp.split(" ", 8)
        "socket:[#{fields[6]}]" if fields[7] == primary_socket && fields[3, 3] == %w[00010000 0001 01]
      end
      fd = File.join(@proc_root, pid.to_s, "fd")
      descriptors = Dir.children(fd)
      unless descriptors.size <= 1024 && sockets.one? && descriptors.any? { |name| File.readlink(File.join(fd, name)) == sockets.first }
        raise Error, "recorded primary kernel socket ownership is unavailable"
      end
    end

    def tmux_client(parent, source)
      clients = process_snapshot(observation_deadline).filter_map do |pid, record|
        next unless record["parent"] == parent

        directory = File.join(@proc_root, pid.to_s)
        next unless executable(directory) == "tmux"

        raw = bounded_bytes(File.join(directory, "cmdline"))
        args = raw.split("\0").reject(&:empty?)
        next unless args.include?("-L")

        label = tmux_label(args, source)
        command_identity(pid, raw).merge("socket_label" => label)
      end
      raise Error, "recorded primary tmux client is ambiguous" unless clients.one?

      clients.first
    end

    def tmux_label(args, workspace)
      label = args[args.index("-L") + 1] if args.count("-L") == 1
      prefix = Regexp.escape(File.basename(workspace))
      unless label&.match?(/\Aovermind-#{prefix}-[A-Za-z0-9_-]{1,160}\z/)
        raise Error, "primary tmux socket label is unknown"
      end
      label
    end

    def command_identity(pid, raw = nil)
      directory = File.join(@proc_root, pid.to_s)
      raw ||= bounded_bytes(File.join(directory, "cmdline"))
      { "pid" => pid, "start_ticks" => process_stat(directory).fetch("start_ticks"),
        "command_sha256" => Digest::SHA256.hexdigest(raw) }
    end

    def orphan_owner(workspace, controller)
      candidates = []
      each_owned_process do |directory|
        name = bounded_bytes(File.join(directory, "comm"), 256).strip
        next unless [ "overmind", "tmux: server" ].include?(name)
        next unless File.realpath(File.join(directory, "cwd")) == workspace
        raise Error, "live primary Overmind prevents orphan discovery" if name == "overmind" && !controller
        next if name == "overmind"
        raise Error, "primary tmux executable is unknown" unless executable(directory) == "tmux"

        label = tmux_label(arguments(directory), workspace)
        next if controller && label != controller.fetch("socket_label")

        candidates << { "kind" => "orphan_tmux", "pid" => File.basename(directory).to_i,
                        "start_ticks" => process_stat(directory).fetch("start_ticks"), "socket_label" => label,
                        "session_name" => File.basename(workspace) }
      end
      raise Error, "primary tmux supervisor is absent or ambiguous" unless candidates.one?

      owner = candidates.first
      if controller
        fields = %w[pid start_ticks command_sha256]
        owner["controller"] = controller.slice(*fields)
        owner["client"] = controller.fetch("client").slice(*fields)
      end
      owner
    end

    def orphan_rows(workspace, controller)
      owner = orphan_owner(workspace, controller)
      label = owner.fetch("socket_label")
      unless tmux(workspace, label, "display-message", "-p", '#{pid}') == owner.fetch("pid").to_s
        raise Error, "primary tmux socket owner changed"
      end
      procfile = controller ? controller.fetch("procfile") : File.join(workspace, "Procfile.dev")
      expected = bounded_bytes(procfile, LIMIT).lines.filter_map do |line|
        next if line.strip.empty? || line.lstrip.start_with?("#")

        role = line.chomp[/\A([A-Za-z][A-Za-z0-9_-]*): .+\z/, 1]
        raise Error, "primary process inventory is unavailable" unless role

        role
      end
      unless expected.uniq.size == expected.size && expected.size <= 32 && (%w[web jobs] - expected).empty?
        raise Error, "primary process inventory is unavailable"
      end

      output = tmux(workspace, label, "list-panes", "-a", "-F", PANE_FORMAT)
      raise Error, "primary pane inventory exceeds its bound" if output.bytesize > LIMIT

      rows = {}
      panes = Set.new
      output.lines.each do |line|
        fields = line.chomp.split("\t", -1)
        session, role, pane, pid, dead, cwd, marker = fields
        unless fields.size == 7 && marker == "owned-pane" && session == owner.fetch("session_name") && expected.include?(role) && !rows.key?(role) &&
            pane.match?(/\A%\d+\z/) && panes.add?(pane) && pid.match?(/\A[1-9]\d*\z/) && %w[0 1].include?(dead)
          raise Error, "primary pane ownership is unknown"
        end
        ticks = pane_ticks(pid, role, cwd, workspace, owner) if dead == "0"
        rows[role] = { "pid" => pid.to_i, "status" => dead == "1" ? "dead" : "running",
                       "start_ticks" => dead == "1" ? nil : ticks, "pane" => pane, "supervisor" => owner }
      end
      unless rows.keys.sort == expected.sort && %w[web jobs].all? { |role| rows.dig(role, "status") == "running" }
        raise Error, "primary pane inventory is incomplete"
      end
      verify_owner(owner)
      rows
    end

    def pane_ticks(pid, role, cwd, workspace, owner)
      directory = File.join(@proc_root, pid)
      record = process_stat(directory)
      args = arguments(directory)
      unless File.stat(directory).uid == Process.uid && record["parent"] == owner["pid"] &&
          File.realpath(File.join(directory, "cwd")) == workspace && cwd == workspace &&
          args.size == 2 && args.first == "sh" && args.last.start_with?("/tmp/overmind-") && File.basename(args.last) == role
        raise Error, "primary pane process identity changed"
      end
      record.fetch("start_ticks")
    end

    def verify_owner(owner, records = nil)
      pid = owner.fetch("pid")
      record = records ? records.fetch(pid, {}) : process_stat(File.join(@proc_root, pid.to_s))
      raise Error, "primary tmux supervisor changed" unless record["start_ticks"] == owner["start_ticks"]

      [ owner["controller"], owner["client"] ].compact.each do |identity|
        id = identity.fetch("pid")
        unless command_identity(id) == identity && (!records || records.dig(id, "start_ticks") == identity["start_ticks"])
          raise Error, "recorded primary controller changed"
        end
      end
    end

    def tmux(workspace, label, *arguments)
      output, status = Open3.capture2(@environment.to_h, "timeout", "--kill-after=1s", "5s", "tmux", "-L", label, *arguments,
        chdir: workspace, err: File::NULL)
      raise Error, "primary tmux ownership is unavailable" unless status.success?

      output.strip
    end
  end
end
