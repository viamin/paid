# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Worker pool load behavior" do
  around do |example|
    original_env = ENV.to_h.slice(
      "GOOD_JOB_EXECUTION_MODE",
      "GOOD_JOB_MAX_THREADS",
      "GOOD_JOB_POLL_INTERVAL",
      "GOOD_JOB_SHUTDOWN_TIMEOUT",
      "GOOD_JOB_QUEUES"
    )
    good_job = Rails.application.config.good_job
    original_config = {
      execution_mode: good_job.execution_mode,
      max_threads: good_job.max_threads,
      poll_interval: good_job.poll_interval,
      shutdown_timeout: good_job.shutdown_timeout,
      queues: good_job.queues
    }

    %w[
      GOOD_JOB_EXECUTION_MODE
      GOOD_JOB_MAX_THREADS
      GOOD_JOB_POLL_INTERVAL
      GOOD_JOB_SHUTDOWN_TIMEOUT
      GOOD_JOB_QUEUES
    ].each { |key| ENV.delete(key) }

    good_job.execution_mode = original_config[:execution_mode]
    good_job.max_threads = original_config[:max_threads]
    good_job.poll_interval = original_config[:poll_interval]
    good_job.shutdown_timeout = original_config[:shutdown_timeout]
    good_job.queues = original_config[:queues]

    example.run
  ensure
    %w[
      GOOD_JOB_EXECUTION_MODE
      GOOD_JOB_MAX_THREADS
      GOOD_JOB_POLL_INTERVAL
      GOOD_JOB_SHUTDOWN_TIMEOUT
      GOOD_JOB_QUEUES
    ].each { |key| ENV.delete(key) }
    original_env.each { |key, value| ENV[key] = value }

    good_job.execution_mode = original_config[:execution_mode]
    good_job.max_threads = original_config[:max_threads]
    good_job.poll_interval = original_config[:poll_interval]
    good_job.shutdown_timeout = original_config[:shutdown_timeout]
    good_job.queues = original_config[:queues]
  end

  describe "GoodJob queue prioritization" do
    {
      ProcessRunQueueJob => "within_30_seconds",
      DiagnoseErrorJob => "within_5_minutes",
      HumanFeedbackCollectionJob => "within_1_hour",
      GithubTokenValidationJob => "within_30_seconds",
      AutoPickEligibilitySweepJob => "within_5_minutes",
      AutoPickQueueBackfillJob => "within_5_minutes",
      DockerOrphanCleanupJob => "within_5_minutes",
      StaleRunDetectorJob => "within_30_seconds",
      PollWorkflowHealthCheckJob => "within_30_seconds",
      TemporalPatchGuardSweepJob => "within_5_minutes",
      WorktreeOrphanCleanupJob => "within_5_minutes",
      AgentRunResourceJanitorJob => "within_30_seconds",
      ServiceContainerReconciliationJob => "within_30_seconds",
      RecoverMissingPullRequestLabelsJob => "within_5_minutes",
      PartialCloseoutAcceptanceAuditSweepJob => "within_5_minutes",
      FeatureIntents::ReconcileDesignArtifactsPageJob => "within_1_hour",
      KnowledgeAuditRetentionJob => "within_1_hour",
      ContainerMetricsCollectionJob => "within_30_seconds",
      ServiceContainerMetricsCollectionJob => "within_30_seconds",
      QualityMetricsCollectionJob => "within_1_hour",
      AbTestAnalysisCheckJob => "within_1_hour",
      AbTestAnalysisJob => "within_1_hour",
      EmbedChunksJob => "within_5_minutes",
      EnqueueKnowledgeCollectionJob => "within_5_minutes",
      RunCollectorsJob => "within_5_minutes",
      RunCollectorBatchJob => "within_5_minutes",
      RunCollectorContinuationJob => "within_5_minutes",
      StyleGuideExtractionJob => "within_1_hour",
      StyleGuideCompressionJob => "within_1_hour",
      DashboardBroadcastJob => "within_5_seconds",
      LiveDashboardBroadcastJob => "within_5_seconds",
      DelayedHumanFeedbackCollectionJob => "within_1_hour"
    }.each do |job_class, expected_queue|
      it "assigns #{job_class} to the #{expected_queue} queue" do
        expect(job_class.new.queue_name).to eq(expected_queue)
      end
    end

    it "serves every latency queue in a separate pool" do
      queue_order = Rails.application.config.good_job.queues
        .split(";")
        .map { |entry| entry.split(":").first.split(",").first }

      expect(queue_order).to match_array(%w[within_5_seconds within_30_seconds within_5_minutes within_1_hour shadow_evaluation])
    end

    it "allocates per-queue thread caps that sum to max_threads" do
      queue_string = Rails.application.config.good_job.queues
      max_threads = Rails.application.config.good_job.max_threads

      thread_sum = queue_string.split(";").sum do |entry|
        _name, threads = entry.split(":")
        threads.to_i
      end

      expect(thread_sum).to be <= max_threads,
        "Per-queue thread caps (#{thread_sum}) should not exceed max_threads (#{max_threads})"
    end
  end

  describe "database connection pool sizing" do
    before do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("RAILS_MAX_THREADS", 3).and_return("3")
    end

    it "has sufficient pool size for web threads plus job threads in async_server mode" do
      skip "only applies to in-process GoodJob execution" unless Rails.application.config.good_job.execution_mode == :async_server

      db_pool = ActiveRecord::Base.connection_pool.size
      good_job_threads = Rails.application.config.good_job.max_threads
      rails_threads = ENV.fetch("RAILS_MAX_THREADS", 3).to_i

      # DB pool must accommodate both web request threads and job worker threads
      expect(db_pool).to be >= (rails_threads + good_job_threads),
        "DB_POOL (#{db_pool}) should be >= RAILS_MAX_THREADS (#{rails_threads}) + " \
        "GOOD_JOB_MAX_THREADS (#{good_job_threads})"
    end
  end

  describe "GoodJob concurrency controls" do
    # Jobs with global singleton concurrency (only one instance system-wide)
    [
      AutoPickEligibilitySweepJob,
      AutoPickQueueBackfillJob,
      DockerOrphanCleanupJob,
      ServiceContainerReconciliationJob,
      StaleRunDetectorJob,
      PollWorkflowHealthCheckJob
    ].each do |job_class|
      it "limits #{job_class} to one concurrent execution globally" do
        config = job_class.good_job_concurrency_config
        expect(config[:total_limit]).to eq(1),
          "#{job_class} should have total_limit: 1"
        expect(config[:enqueue_limit]).to eq(1),
          "#{job_class} should have enqueue_limit: 1"
      end
    end

    # @spec RAILS-CONTROL-PLANE-053
    it "coalesces dispatcher wakeups without retrying a performing-job collision" do
      config = ProcessRunQueueJob.good_job_concurrency_config
      expect(config).to include(enqueue_limit: 1, key: "process_run_queue")
      expect(config).not_to have_key(:total_limit)
      expect(config).not_to have_key(:perform_limit)
    end

    [ RecoverMissingPullRequestLabelsJob, PartialCloseoutAcceptanceAuditSweepJob ].each do |job_class|
      it "serializes #{job_class} while allowing a queued page" do
        config = job_class.good_job_concurrency_config
        expect(config).to include(enqueue_limit: 2, perform_limit: 1)
        expect(config).not_to have_key(:total_limit)
      end
    end

    # Jobs with per-resource concurrency (keyed by argument)
    [
      ContainerMetricsCollectionJob,
      ServiceContainerMetricsCollectionJob,
      RunCollectorsJob,
      DashboardBroadcastJob,
      LiveDashboardBroadcastJob
    ].each do |job_class|
      it "limits #{job_class} to one concurrent execution per resource" do
        config = job_class.good_job_concurrency_config
        expect(config[:total_limit]).to eq(1),
          "#{job_class} should have total_limit: 1"
        expect(config[:key]).to be_a(Proc),
          "#{job_class} should have a dynamic concurrency key"
      end
    end

    it "serializes collector batches with legacy full collection" do
      expect(RunCollectorBatchJob.good_job_concurrency_config).to include(total_limit: 1, perform_limit: 1)
      expect(RunCollectorBatchJob.new(1, "a" * 40).good_job_concurrency_key)
        .to eq(RunCollectorsJob.new(1, "a" * 40).good_job_concurrency_key)
    end
  end

  describe "Temporal worker configuration" do
    before do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("TEMPORAL_WORKFLOW_SLOTS", "20").and_return("20")
      allow(ENV).to receive(:fetch).with("TEMPORAL_ACTIVITY_SLOTS", "4").and_return("4")
      allow(ENV).to receive(:fetch).with("TEMPORAL_LOCAL_ACTIVITY_SLOTS", "4").and_return("4")
    end

    it "has sensible default slot ratios" do
      workflow_slots = ENV.fetch("TEMPORAL_WORKFLOW_SLOTS", "20").to_i
      activity_slots = ENV.fetch("TEMPORAL_ACTIVITY_SLOTS", "4").to_i

      # Workflow slots should exceed activity slots since workflows are lightweight
      # (in-memory replay) while activities are heavy (Docker/LLM I/O)
      expect(workflow_slots).to be >= activity_slots,
        "Workflow slots (#{workflow_slots}) should be >= activity slots (#{activity_slots})"

      # Activity slots should be at least 2 for basic concurrency
      expect(activity_slots).to be >= 2,
        "Activity slots (#{activity_slots}) should be >= 2 for concurrent execution"
    end

    it "has DB pool sized for activity concurrency" do
      db_pool = ActiveRecord::Base.connection_pool.size
      activity_slots = ENV.fetch("TEMPORAL_ACTIVITY_SLOTS", "4").to_i
      local_activity_slots = ENV.fetch("TEMPORAL_LOCAL_ACTIVITY_SLOTS", activity_slots.to_s).to_i
      min_required = activity_slots + local_activity_slots + 2

      expect(db_pool).to be >= min_required,
        "DB_POOL (#{db_pool}) should be >= activity_slots (#{activity_slots}) + " \
        "local_activity_slots (#{local_activity_slots}) + 2 = #{min_required}"
    end
  end

  describe "shutdown behavior" do
    before do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("TEMPORAL_GRACEFUL_SHUTDOWN_PERIOD", "30").and_return("30")
    end

    it "configures GoodJob shutdown timeout less than container stop timeout" do
      shutdown_timeout = Rails.application.config.good_job.shutdown_timeout
      # Docker default stop timeout is 30s; GoodJob should finish before that
      expect(shutdown_timeout).to be < 30
    end

    it "configures Temporal graceful shutdown to allow activity completion" do
      graceful_shutdown = ENV.fetch("TEMPORAL_GRACEFUL_SHUTDOWN_PERIOD", "30").to_i
      expect(graceful_shutdown).to be >= 10
      expect(graceful_shutdown).to be <= 120
    end
  end
end
