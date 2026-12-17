# frozen_string_literal: true

module TemporalWorkers
  # Truthful classification of poll-role progress, separating a live worker
  # process from a role that is actually polling. A process heartbeat proves
  # only liveness; poll progress and server-observed activity heartbeats prove
  # the role is serving its queue. When a proved-alive worker has stopped
  # making any progress while server-owned poll work waits, the classifier
  # publishes a single bounded recovery; unknown ownership never authorizes
  # stopping a worker.
  #
  # Intentionally exceeds the class size target: the classification is one
  # cohesive decision over three evidence sources, and extracting its halves
  # would pass the same evidence bundle between them without reducing it.
  # @spec TEMPORAL-ORCHESTRATION-037
  class ClassifyPollProgress
    ROLE = "poll"
    READINESS_MAX_AGE = 5.minutes
    MARKER_NAME = "paid-worker-ready-temporal_worker-poll"
    MAX_MARKER_BYTES = 1.megabyte

    Result = Data.define(:state, :evidence, :recovery) do
      def stalled? = state == :stalled
    end

    # Bounded recovery for a verified stalled poll worker: one
    # admission-aware restart of the poll role only. Workflow histories,
    # retry budgets, activity deadlines and the agent role are preserved.
    # Cancellation, workflow reset, retry renewal, force-stops and repeated
    # unverified attempts are outside recovery and remain operator
    # decisions (#5552).
    Recovery = Data.define(:role, :target_pids) do
      ACTION = :admission_aware_restart
      ATTEMPT_LIMIT = 1

      def action = ACTION
      def attempt_limit = ATTEMPT_LIMIT
      def poll_role_only? = role == ROLE
    end

    def self.call(projects:, environment: Rails.env, env: ENV, clock: -> { Time.current },
      readiness: WorkerReadinessObservation)
      new(projects:, environment:, env:, clock:, readiness:).call
    end

    def initialize(projects:, environment:, env:, clock:, readiness:)
      @projects = Array(projects)
      @environment = environment.to_s
      @env = env
      @clock = clock
      @readiness = readiness
    end

    def call
      return unknown(projects: 0) if projects.empty?
      return progressing if fresh_progress?

      statuses = project_statuses
      return unknown(projects: projects.length) unless statuses

      return long_task if statuses.any? { |project, status| fresh_heartbeat?(project, status) }

      alive = live_worker_pids
      return alive.fetch(:result) if alive.key?(:result)

      stalled_or_idle(alive.fetch(:pids), statuses)
    end

    private

    attr_reader :clock, :env, :environment, :projects, :readiness

    def observed_at = clock.call

    def fresh_progress?
      projects.any? do |project|
        project.last_polled_at.present? && !project.poll_stale?
      end
    end

    # Server-observed workflow status per project. A visibility failure of
    # the poll-progress query returns nil: the classifier cannot separate a
    # stalled worker from an unreachable server, so it must not act.
    def project_statuses
      projects.to_h do |project|
        [ project, ProjectWorkflowManager.workflow_status(project) ]
      end
    rescue Temporalio::Error::RPCError
      nil
    end

    def fresh_heartbeat?(project, status)
      heartbeat_at = status[:last_activity_heartbeat_at]
      heartbeat_at && heartbeat_at >= observed_at - project.poll_staleness_window
    end

    # Fresh inventory of poll-role liveness, read after the server evidence
    # so the recovery target names the currently observed process.
    def live_worker_pids
      rows = readiness.for_role(ROLE, environment:).to_a
      fresh = rows.select { |row| row.heartbeat_at >= observed_at - READINESS_MAX_AGE }
      return { pids: fresh.map(&:pid).uniq } if fresh.any?

      return { result: unknown(projects: projects.length) } if rows.empty?

      marker = verify_marker(rows)
      marker || { result: unknown(projects: projects.length) }
    end

    # A locally readable role marker whose pid and process start-time
    # identity still match a live process proves the worker is alive even
    # after its database beats stopped (the 2026-11-26 stall signature).
    def verify_marker(rows)
      payload = read_marker
      pid = payload && payload["pid"]
      return nil unless pid.is_a?(Integer)
      return nil unless rows.any? { |row| row.pid == pid }

      case process_state(pid, payload.dig("admission", "process_start_ticks"))
      when :live then { pids: [ pid ] }
      when :gone, :replaced then { result: Result.new(state: :process_down, evidence: { marker_pid: pid }, recovery: nil) }
      end
    end

    def read_marker
      JSON.parse(File.open(marker_path) { |file| file.read(MAX_MARKER_BYTES + 1) })
    rescue Errno::ENOENT, JSON::ParserError, IOError, SystemCallError
      nil
    end

    def marker_path
      File.join(File.dirname(Paid::WorkerReadiness.file_path(env)), MARKER_NAME)
    end

    def process_state(pid, expected_start_ticks)
      return :unknown unless expected_start_ticks.is_a?(Integer)

      stat = File.read("/proc/#{pid}/stat")
      return :replaced unless expected_start_ticks == Paid::WorkerAdmission.proc_stat_field(stat, 19).to_i
      return :gone if Paid::WorkerAdmission.proc_stat_field(stat, 0) == "Z"

      :live
    rescue Errno::ENOENT
      :gone
    rescue SystemCallError
      :unknown
    end

    def stalled_or_idle(pids, statuses)
      running = statuses.count { |_, status| status[:running] }
      return Result.new(state: :no_server_work, evidence: { running_workflows: 0 }, recovery: nil) if running.zero?

      Result.new(
        state: :stalled,
        evidence: { running_workflows: running, target_pids: pids },
        recovery: Recovery.new(role: ROLE, target_pids: pids)
      )
    end

    def progressing
      Result.new(state: :progressing, evidence: { projects: projects.length }, recovery: nil)
    end

    def long_task
      Result.new(state: :long_task, evidence: { projects: projects.length }, recovery: nil)
    end

    def unknown(projects:)
      Result.new(state: :unknown, evidence: { projects: }, recovery: nil)
    end
  end
end
