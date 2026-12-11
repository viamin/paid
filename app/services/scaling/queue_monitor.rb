# frozen_string_literal: true

module Scaling
  class QueueMonitor
    GOOD_JOB_QUEUES = WorkerSettings::GoodJobQueues::TARGETS.keys.freeze

    DEFAULT_THRESHOLDS = {
      good_job: {
        warning: 50,
        critical: 200
      },
      temporal: {
        warning: 100,
        critical: 500
      },
      agent_run_queue: {
        warning: 20,
        critical: 50
      }
    }.freeze

    Result = Struct.new(:queue_depths, :alerts, :healthy?, keyword_init: true)
    QueueDepth = Struct.new(:name, :type, :depth, :threshold_warning, :threshold_critical, :status,
      :latency_seconds, :target_latency_seconds, keyword_init: true)
    Alert = Struct.new(:queue_name, :queue_type, :depth, :threshold, :severity,
      :latency_seconds, :target_latency_seconds, keyword_init: true)

    CACHE_TTL = 6.minutes
    FALLBACK_CACHE_TTL = 1.minute

    def self.call(...)
      new(...).call
    end

    # Returns cached Result for an account's dashboard, avoiding synchronous
    # Temporal RPC on the Puma request thread. Falls back to a lightweight
    # result (GoodJob + agent_run queues only, no Temporal) on cache miss.
    def self.cached_for_account(account)
      data = Rails.cache.read(cache_key(account))
      return deserialize(data) if data

      # Cache miss: return lightweight result without Temporal RPC
      result = new(account: account, skip_temporal: true).call
      write_cache(account, result, expires_in: FALLBACK_CACHE_TTL)
      result
    end

    def self.cache_key(account)
      "scaling/queue_monitor/v2/#{account.id}"
    end

    def self.write_cache(account, result, expires_in: CACHE_TTL)
      Rails.cache.write(cache_key(account), serialize(result), expires_in: expires_in)
    end

    def self.serialize(result)
      {
        queue_depths: result.queue_depths.map { |d|
          { name: d.name, type: d.type, depth: d.depth,
            threshold_warning: d.threshold_warning, threshold_critical: d.threshold_critical,
            status: d.status, latency_seconds: d.latency_seconds, target_latency_seconds: d.target_latency_seconds }
        },
        alerts: result.alerts.map { |a|
          { queue_name: a.queue_name, queue_type: a.queue_type,
            depth: a.depth, threshold: a.threshold, severity: a.severity,
            latency_seconds: a.latency_seconds, target_latency_seconds: a.target_latency_seconds }
        },
        healthy: result.healthy?
      }
    end

    def self.deserialize(data)
      depths = data[:queue_depths].map { |d| QueueDepth.new(**d) }
      alerts = data[:alerts].map { |a| Alert.new(**a) }
      Result.new(queue_depths: depths, alerts: alerts, healthy?: data[:healthy])
    end

    def initialize(account: nil, thresholds: {}, only: nil, precomputed_depth: nil, skip_temporal: false)
      @account = account
      @thresholds = DEFAULT_THRESHOLDS.deep_merge(thresholds)
      @only = only
      @precomputed_depth = precomputed_depth
      @skip_temporal = skip_temporal
    end

    def call
      depths = []
      alerts = []

      unless only == :agent_run_queue
        depths.concat(measure_good_job_queues)
        depths.concat(measure_temporal_queues) unless skip_temporal
      end
      depths.concat(measure_agent_run_queue) if only.nil? || only == :agent_run_queue

      depths.each do |depth|
        alert = evaluate_threshold(depth)
        alerts << alert if alert
      end

      log_results(depths, alerts)

      Result.new(
        queue_depths: depths,
        alerts: alerts,
        healthy?: alerts.none? { |a| a.severity == :critical }
      )
    end

    private

    attr_reader :account, :thresholds, :only, :precomputed_depth, :skip_temporal

    # @spec RAILS-CONTROL-PLANE-048
    def measure_good_job_queues
      now = Time.current
      rows = GoodJob::Job.where(finished_at: nil, performed_at: nil, locked_at: nil, locked_by_id: nil)
        .where("COALESCE(scheduled_at, created_at) <= ?", now)
        .group(:queue_name)
        .pluck(:queue_name, Arel.sql("COUNT(*)"), Arel.sql("MIN(COALESCE(scheduled_at, created_at))"))
        .to_h { |name, count, oldest| [ name, [ count, oldest ] ] }

      (GOOD_JOB_QUEUES | rows.keys).map do |queue_name|
        depth, oldest = rows.fetch(queue_name, [ 0, nil ])
        target = WorkerSettings::GoodJobQueues::TARGETS[queue_name]
        latency = oldest ? [ now - oldest, 0 ].max.round(1) : 0
        QueueDepth.new(
          name: queue_name,
          type: :good_job,
          depth: depth,
          threshold_warning: thresholds.dig(:good_job, :warning),
          threshold_critical: thresholds.dig(:good_job, :critical),
          status: target ? latency_status(latency, target) : status_for(depth, :good_job),
          latency_seconds: latency,
          target_latency_seconds: target
        )
      end
    end

    def latency_status(latency, target)
      return :critical if latency > target
      return :warning if latency >= target * 0.8

      :ok
    end

    def measure_temporal_queues
      [ Paid.poll_task_queue, Paid.agent_task_queue ].flat_map do |task_queue|
        depth = fetch_temporal_queue_depth(task_queue)

        QueueDepth.new(
          name: task_queue,
          type: :temporal,
          depth: depth,
          threshold_warning: thresholds.dig(:temporal, :warning),
          threshold_critical: thresholds.dig(:temporal, :critical),
          status: status_for(depth, :temporal)
        )
      end
    rescue => e
      Rails.logger.warn(
        message: "scaling.queue_monitor.temporal_unavailable",
        error: e.message
      )
      []
    end

    def measure_agent_run_queue
      depth = if precomputed_depth.nil?
        if account
          AgentRun.waiting.joins(:project)
            .where(projects: { account_id: account.id })
            .count
        else
          AgentRun.waiting.count
        end
      else
        precomputed_depth
      end

      [
        QueueDepth.new(
          name: "agent_runs",
          type: :agent_run_queue,
          depth: depth,
          threshold_warning: thresholds.dig(:agent_run_queue, :warning),
          threshold_critical: thresholds.dig(:agent_run_queue, :critical),
          status: status_for(depth, :agent_run_queue)
        )
      ]
    end

    def fetch_temporal_queue_depth(task_queue)
      client = Paid.temporal_client
      sanitized_queue = task_queue.gsub("\\", "\\\\\\\\").gsub("'", "\\\\'")
      query = "TaskQueue = '#{sanitized_queue}' AND ExecutionStatus = 'Running'"
      client.count_workflows(query).count
    rescue => e
      Rails.logger.warn(
        message: "scaling.queue_monitor.temporal_count_failed",
        task_queue: task_queue,
        error: e.message
      )
      0
    end

    def status_for(depth, queue_type)
      critical = thresholds.dig(queue_type, :critical)
      warning = thresholds.dig(queue_type, :warning)

      if critical && depth >= critical
        :critical
      elsif warning && depth >= warning
        :warning
      else
        :ok
      end
    end

    def evaluate_threshold(depth)
      return if depth.status == :ok

      Alert.new(
        queue_name: depth.name,
        queue_type: depth.type,
        depth: depth.depth,
        threshold: depth.target_latency_seconds || ((depth.status == :critical) ? depth.threshold_critical : depth.threshold_warning),
        severity: depth.status,
        latency_seconds: depth.latency_seconds,
        target_latency_seconds: depth.target_latency_seconds
      )
    end

    def log_results(depths, alerts)
      Rails.logger.info(
        message: "scaling.queue_monitor.completed",
        queue_count: depths.size,
        alert_count: alerts.size,
        depths: depths.map { |d|
          { name: d.name, type: d.type, depth: d.depth, status: d.status,
            latency_seconds: d.latency_seconds, target_latency_seconds: d.target_latency_seconds }
        }
      )

      alerts.each do |alert|
        Rails.logger.warn(
          message: "scaling.queue_monitor.threshold_exceeded",
          queue_name: alert.queue_name,
          queue_type: alert.queue_type,
          depth: alert.depth,
          threshold: alert.threshold,
          severity: alert.severity
        )
      end
    end
  end
end
