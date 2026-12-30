# frozen_string_literal: true

require "rails_helper"

# @spec RAILS-CONTROL-PLANE-045
RSpec.describe ApplicationJob, :no_db do
  let(:expected_queue_assignments) do
    {
      within_1_hour: %w[
        AbTestAnalysisCheckJob
        AbTestAnalysisJob
        AgentComboImageCleanupJob
        AgentRunPatternDetectorContinuationJob
        AgentRunPatternDetectorJob
        AgentRunResourceProfileRefreshJob
        AnomalyDetectionJob
        AppleVerificationBundleRetentionSweepJob
        AuditEventRetentionJob
        BillingPeriodManagementJob
        CaptureAgentRunSessionSummaryJob
        DelayedHumanFeedbackCollectionJob
        ExecutionAuditEventRetentionJob
        FeatureIntents::DesignArtifactReconciliationSweepJob
        FeatureIntents::ReconcileDesignArtifactsJob
        FeatureIntents::ReconcileDesignArtifactsPageJob
        FreeModels::SyncJob
        HumanFeedbackCollectionJob
        KnowledgeAuditRetentionJob
        KnowledgeEvolutionJob
        LlmOutputMetricFeedbackCollectionJob
        ModelsSyncJob
        OrphanBranchReaperJob
        PgHeroCleanHistoryJob
        PgHeroOverviewScanJob
        PromptEvolutionJob
        QualityMetricsCollectionJob
        ScheduledMutationSweepJob
        ScreenshotCleanupJob
        StyleGuideCompressionJob
        StyleGuideEvolutionJob
        StyleGuideExtractionJob
      ],
      within_5_minutes: %w[
        AcceptanceAuditRetryJob
        AccountHealthCheckSweepJob
        AnalyzeIssueFollowupBackfillJob
        AppleVerificationDispatchJob
        AppleVerificationRetryJob
        ApplyRemediationDecisionJob
        AutoPickEligibilitySweepJob
        AutoPickQueueBackfillJob
        AutoReleaseEvaluationJob
        AutoResolveCloseoutJob
        BuildReviewDependencyImageJob
        ChatInvestigations::RunJob
        ChatSessions::ProvisionContainerJob
        ChatSessions::ReenqueuePendingProvisionJob
        CloseoutVerificationJob
        CloseoutVerificationReconciliationSweepJob
        CloseoutVerificationRetrySweepJob
        CoordinationExperimentResolutionJob
        CoordinationPolicyEvolutionJob
        CycleAnalysisJob
        DependabotAutoMergeJob
        DependencyBackfillJob
        DependencyCycleReconciliationJob
        DesignDeliveryJob
        DesignDeliverySweepJob
        DiagnoseErrorJob
        DockerDiskCleanupJob
        DockerOrphanCleanupJob
        EmbedChunksJob
        EnqueueKnowledgeCollectionJob
        EvaluateProjectReadinessJob
        FailureRecoveryDecisionJob
        FeatureIntents::AssessFacetJob
        FeatureIntents::EvaluateCriteriaClarityJob
        Github::Installations::SyncJob
        HandleExceptionJob
        IntentConformance::ReviewJob
        Issues::AssessPartialCompletionJob
        Issues::SyncPriorityLabelsToPullRequestJob
        LegacyPartialCloseoutReconciliationSweepJob
        LinearTicketSyncJob
        LiveTargetCloseoutVerificationSweepJob
        MainCiSweepJob
        ModelHealthCheckJob
        OpenrouterZdr::SyncJob
        PartialCloseoutAcceptanceAuditSweepJob
        PartialCloseoutProjectionReconciliationSweepJob
        PartialCloseouts::ValidateEvidenceJob
        PartialCloseouts::ValidateSubmittedEvidenceJob
        PgHeroCaptureSpaceStatsJob
        PoolReplenishmentJob
        PreviewSessions::ProvisionJob
        ProjectConventions::OpenHookGuardrailPullRequestJob
        ProjectHealthCheckJob
        PullRequestImplementationLinkBackfillJob
        QdrantCollectionCleanupJob
        ReassessAutomaticConflictScopeJob
        ReassessConflictRepairScopeJob
        RecomputePartialCloseoutProjectionJob
        ReconcileImageExecutionsJob
        RecoverMissingPullRequestLabelsJob
        RecoverTechnicalEnhancementStopJob
        RemediationDecisionOutcomeJob
        RevertRemediationDecisionJob
        ReviewDependencyImages::PrewarmJob
        ReviewThreads::RetryVerificationJob
        RunCollectorBatchJob
        RunCollectorContinuationJob
        RunCollectorsJob
        RunnerQuotaBalanceJob
        TechnicalPrerequisiteValidationJob
        TechnicalPrerequisiteValidationSweepJob
        TemporalPatchGuardSweepJob
        TrustedMeasurements::RunCheckJob
        WorktreeOrphanCleanupJob
      ],
      within_30_seconds: %w[
        AgentRunCancellationJob
        AgentRunResourceJanitorJob
        AppleVerificationHostSafetyJob
        AppleVerificationRecoveryJob
        AppleVerificationTimeoutJob
        AppleVerificationWithheldRunSweepJob
        ChatSessions::AutoResumeRateLimitedSweepJob
        ChatSessions::IdleReaperJob
        ChatTurns::RecoverStalledTurnJob
        ChatTurns::StallDetectorJob
        ClaudeAuthHealthCheckJob
        ClaudeCredentialKeepWarmJob
        ContainerMetricsCollectionJob
        DispatchCircuitBreakerOutcomeJob
        DispatchCircuitBreakerRecoveryJob
        ExecutionControlParkCleanupJob
        ExecutionResourceReconciliationJob
        FeatureIntents::CancelOnClosedDesignPrJob
        GithubTokenHealthCheckJob
        GithubTokenValidationJob
        Issues::ReenqueueEligibleJob
        Knowledge::ContextIntake::GenerateFollowUpQuestionsJob
        MainCiReconciliationJob
        Notifications::CheckProviderQuotasJob
        Notifications::CheckRunnerQuotasJob
        Onboarding::ValidateChatApiKeyJob
        PgHeroCaptureQueryStatsJob
        PollWorkflowHealthCheckJob
        PreviewSessions::ExpireJob
        ProcessRunQueueJob
        ProjectDashboardMetricsSweepJob
        QualityAlerts::CheckGateJob
        QueueMonitorJob
        RetryFailedAutoPickCreatePrJob
        RetryFailedManualIssueCreatePrJob
        RetryFailedManualRunJob
        RetryTimedOutIssueGoalJob
        Runners::RecoverParkedRunsJob
        Runners::RefreshQuotaSnapshotsJob
        ServiceContainerMetricsCollectionJob
        ServiceContainerReconciliationJob
        SourceClosureRecoveryJob
        StaleRunDetectorJob
      ],
      within_5_seconds: %w[
        ChatSessions::ProcessMessageJob
        ChatSessions::ResolveToolCallJob
        ChatSessions::ResumeRateLimitedJob
        DashboardBroadcastJob
        LiveDashboardBroadcastJob
      ],
      shadow_evaluation: %w[
        ShadowEvaluationExecutionJob
      ]
    }
  end

  it "assigns every job to its reviewed latency class" do
    expected_queue_assignments.each do |queue, names|
      names.each do |name|
        expect(name.constantize.new.queue_name).to eq(queue.to_s), "#{name} must use #{queue}"
      end
    end
  end

  it "includes namespaced and inherited jobs in the inventory" do
    jobs = Dir[Rails.root.join("app/jobs/**/*_job.rb")].map do |file|
      file.delete_prefix("#{Rails.root}/app/jobs/").delete_suffix(".rb").camelize
    end - [ "ApplicationJob" ]

    expect(expected_queue_assignments.values.flatten).to match_array(jobs)
  end

  it "lets scheduled jobs use their reviewed class routing" do
    Rails.application.config.good_job.cron.each_value do |entry|
      expect(entry).not_to have_key(:queue)
    end
  end

  it "keeps interactive work isolated from dispatch and expensive calculations" do
    expect(ChatSessions::ProcessMessageJob.new.queue_name).to eq("within_5_seconds")
    expect(ChatSessions::ResolveToolCallJob.new.queue_name).to eq("within_5_seconds")
    expect(ProcessRunQueueJob.new.queue_name).to eq("within_30_seconds")
    expect(AgentRunCancellationJob.new.queue_name).to eq("within_30_seconds")
    expect(AgentRunResourceProfileRefreshJob.new.queue_name).to eq("within_1_hour")
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "enqueues scheduler wakes without waiting for an outer transaction" do
    expect(ProcessRunQueueJob.enqueue_after_transaction_commit).to be(false)
  end

  # @spec RAILS-CONTROL-PLANE-052
  it "keeps background preparation out of the interactive worker" do
    expect(ChatSessions::ProvisionContainerJob.new.queue_name).to eq("within_5_minutes")
    expect(ChatSessions::ReenqueuePendingProvisionJob.new.queue_name).to eq("within_5_minutes")
    expect(Knowledge::ContextIntake::GenerateFollowUpQuestionsJob.new.queue_name).to eq("within_30_seconds")
    expect(Onboarding::ValidateChatApiKeyJob.new.queue_name).to eq("within_30_seconds")
    expect(ChatSessions::ResumeRateLimitedJob.new.queue_name).to eq("within_5_seconds")
    expect(DashboardBroadcastJob.new.queue_name).to eq("within_5_seconds")
    expect(LiveDashboardBroadcastJob.new.queue_name).to eq("within_5_seconds")
  end
end
