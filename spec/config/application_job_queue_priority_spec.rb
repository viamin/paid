# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApplicationJob, :no_db do # @spec UNIFIED-WORK-ITEMS-002 CONTAINER-RUNTIME-064 RAILS-CONTROL-PLANE-044
  let(:expected_queue_assignments) do
    {
      default: %w[
        AcceptanceAuditRetryJob
        AgentRunCancellationJob
        AgentRunResourceProfileRefreshJob
        AnomalyDetectionJob
        AutoReleaseEvaluationJob
        DependabotAutoMergeJob
        DiagnoseErrorJob
        DispatchCircuitBreakerOutcomeJob
        EvaluateProjectReadinessJob
        ExecutionControlParkCleanupJob
        FailureRecoveryDecisionJob
        GithubTokenValidationJob
        HandleExceptionJob
        MainCiReconciliationJob
        MainCiSweepJob
        ModelsSyncJob
        ProcessRunQueueJob
        ProjectHealthCheckJob
        QdrantCollectionCleanupJob
        ReassessAutomaticConflictScopeJob
        ReassessConflictRepairScopeJob
        RecomputePartialCloseoutProjectionJob
        RecoverTechnicalEnhancementStopJob
        RetryFailedAutoPickCreatePrJob
        RetryFailedManualIssueCreatePrJob
        RetryFailedManualRunJob
        RetryTimedOutIssueGoalJob
        SourceClosureRecoveryJob
      ],
      maintenance: %w[
        AnalyzeIssueFollowupBackfillJob
        AccountHealthCheckSweepJob
        AgentComboImageCleanupJob
        AutoPickEligibilitySweepJob
        AutoPickQueueBackfillJob
        AutoResolveCloseoutJob
        AgentRunPatternDetectorJob
        AgentRunPatternDetectorContinuationJob
        AgentRunResourceJanitorJob
        AppleVerificationBundleRetentionSweepJob
        AppleVerificationDispatchJob
        AppleVerificationHostSafetyJob
        AppleVerificationRecoveryJob
        AppleVerificationRetryJob
        AppleVerificationWithheldRunSweepJob
        AppleVerificationTimeoutJob
        ApplyRemediationDecisionJob
        AuditEventRetentionJob
        BillingPeriodManagementJob
        DependencyBackfillJob
        DependencyCycleReconciliationJob
        DispatchCircuitBreakerRecoveryJob
        DockerDiskCleanupJob
        DockerOrphanCleanupJob
        ClaudeAuthHealthCheckJob
        ClaudeCredentialKeepWarmJob
        CloseoutVerificationReconciliationSweepJob
        CoordinationExperimentResolutionJob
        CoordinationPolicyEvolutionJob
        ExecutionAuditEventRetentionJob
        ExecutionResourceReconciliationJob
        FreeModels::SyncJob
        GithubTokenHealthCheckJob
        KnowledgeAuditRetentionJob
        LegacyPartialCloseoutReconciliationSweepJob
        LinearTicketSyncJob
        LiveTargetCloseoutVerificationSweepJob
        CloseoutVerificationRetrySweepJob
        ModelHealthCheckJob
        OrphanBranchReaperJob
        PartialCloseoutAcceptanceAuditSweepJob
        PartialCloseoutProjectionReconciliationSweepJob
        PgHeroOverviewScanJob
        PollWorkflowHealthCheckJob
        PoolReplenishmentJob
        ProjectDashboardMetricsSweepJob
        PromptEvolutionJob
        QueueMonitorJob
        RemediationDecisionOutcomeJob
        ReconcileImageExecutionsJob
        RecoverMissingPullRequestLabelsJob
        FeatureIntents::ReconcileDesignArtifactsPageJob
        RevertRemediationDecisionJob
        RunnerQuotaBalanceJob
        ScreenshotCleanupJob
        ServiceContainerReconciliationJob
        StaleRunDetectorJob
        StyleGuideEvolutionJob
        TemporalPatchGuardSweepJob
        TechnicalPrerequisiteValidationSweepJob
        WorktreeOrphanCleanupJob
      ],
      metrics: %w[
        AbTestAnalysisCheckJob
        AbTestAnalysisJob
        ContainerMetricsCollectionJob
        PgHeroCaptureQueryStatsJob
        PgHeroCaptureSpaceStatsJob
        PgHeroCleanHistoryJob
        QualityMetricsCollectionJob
        ScheduledMutationSweepJob
        ServiceContainerMetricsCollectionJob
      ],
      knowledge: %w[
        CaptureAgentRunSessionSummaryJob
        EmbedChunksJob
        EnqueueKnowledgeCollectionJob
        KnowledgeEvolutionJob
        RunCollectorsJob
        RunCollectorBatchJob
        RunCollectorContinuationJob
        StyleGuideCompressionJob
        StyleGuideExtractionJob
      ],
      low_priority: %w[
        BuildReviewDependencyImageJob
        CloseoutVerificationJob
        CycleAnalysisJob
        DashboardBroadcastJob
        DelayedHumanFeedbackCollectionJob
        LiveDashboardBroadcastJob
        LlmOutputMetricFeedbackCollectionJob
        HumanFeedbackCollectionJob
        TechnicalPrerequisiteValidationJob
      ],
      shadow_evaluation: %w[
        ShadowEvaluationExecutionJob
      ]
    }
  end

  it "assigns each job to its expected queue" do
    expected_queue_assignments.each do |queue_name, job_classes|
      job_classes.each do |job_class_name|
        job = job_class_name.constantize.new
        expect(job.queue_name).to eq(queue_name.to_s),
          "Expected #{job_class_name} to be in #{queue_name} queue, " \
          "but found it in #{job.queue_name}"
      end
    end
  end

  it "assigns every job to a known queue" do
    all_expected = expected_queue_assignments.values.flatten
    job_files = Dir[Rails.root.join("app/jobs/*_job.rb")]
    job_classes = job_files.map { |f| File.basename(f, ".rb").camelize }

    # Exclude ApplicationJob which is the base class
    job_classes -= %w[ApplicationJob]

    unassigned = job_classes - all_expected
    expect(unassigned).to be_empty,
      "Jobs not assigned to any queue in the priority spec: #{unassigned.join(", ")}. " \
      "Add them to expected_queue_assignments."
  end
end
