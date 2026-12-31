# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::AutoAudit do
  let_it_be(:account, refind: true) do
    TenantContext.with_system_access { create(:account) }
  end
  let_it_be(:owner, refind: true) do
    TenantContext.with_system_access { create(:user, account:) }
  end
  let_it_be(:project, refind: true) do
    TenantContext.with_system_access { create(:project, acceptance_audit_max_attempts: 3, account:, created_by: owner, auto_pick_enabled: true) }
  end
  let(:issue) { create(:issue, project:, github_state: "open", paid_state: "completed") }

  before do
    owner.account = account
    project.account = account
    project.created_by = owner
    create(:issue, :pull_request, project:, parent_issue: issue, github_number: 12,
      github_state: "closed", pr_review_phase: "merged")
  end

  def human_prerequisite_notification
    create(:notification, :error, account:, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      title: "Record the independent acceptance decision")
  end

  def recorded_inventory(names = [ "Retain native evidence", "Retain release evidence" ])
    revision = PartialCloseouts::Assessment.intent_revision_for(issue)
    inventory = names.map do |name|
      { "id" => PartialCloseouts::Assessment.inventory_id(issue:, intent_revision: revision, criterion: name), "criterion" => name }
    end
    create(:agent_run, :completed, project:, issue:, goal: "analyze_issue", reconciliation: { "assessment" => {
      "intent_revision" => revision, "criterion_inventory_source_revision" => revision,
      "criterion_inventory" => inventory,
      "criteria" => names.map { |name| { "criterion" => name, "state" => "unknown" } }
    } })
    [ revision, names, inventory ]
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "refreshes an incomplete recorded scope within the existing evidence-generation allowance" do
    revision, names, inventory = recorded_inventory
    first = described_class.call(issue:)
    expect(first).to be_scheduled
    first.agent_run.update!(status: "completed", completed_at: Time.current,
      reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(first.agent_run, {
        "criterion_inventory_source_revision" => revision, "criterion_inventory" => inventory.first(1),
        "criteria" => [ { "criterion" => names.first, "state" => "satisfied" } ], "gaps" => []
      }) })

    second = described_class.call(issue:)

    expect(second).to be_scheduled
    expect(second.agent_run.goal).to eq("analyze_issue")
    expect(described_class.attempt_count(issue, first.agent_run.continuation_request.evidence.fetch("source_revision"))).to eq(2)
    expect(described_class.maximum_attempts(issue)).to eq(project.acceptance_audit_max_attempts)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "shares one recorded-scope lookup across a current automatic sweep" do
    revision, names, inventory = recorded_inventory
    first = described_class.call(issue:)
    first.agent_run.update!(status: "completed", completed_at: Time.current,
      reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(first.agent_run, {
        "criterion_inventory_source_revision" => revision, "criterion_inventory" => inventory,
        "criteria" => names.map { |name| { "criterion" => name, "state" => "unknown" } }, "gaps" => []
      }) })
    queries = []
    subscriber = ->(*args) { queries << ActiveSupport::Notifications::Event.new(*args).payload[:sql] }

    result = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      described_class.call(issue:)
    end

    expect(result.code).to eq(:assessment_current)
    expect(queries.grep(/jsonb_path_query_array/).size).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-066
  context "when an audit failed during provider execution" do
    let(:first) { described_class.call(issue:).agent_run }
    let(:attempt) { { "oom_killed" => "true", "memory_limit_bytes" => 1.gigabyte.to_s } }

    before do
      first.update!(status: "failed", completed_at: Time.current,
        external_metadata: { "requested_resources" => { "memory_bytes" => 4.gigabytes } },
        reconciliation: { "acceptance_audit_failure" => {
          "category" => "configuration_error", "attempt_trace" => { "attempts" => [ attempt, { "phase" => "setup" } ] }
        } })
    end

    it "admits a fresh report with more memory even after a fallback setup failure" do
      result = described_class.call(issue:)

      expect(result).to be_scheduled
      expect(first.reload.status).to eq("failed")
      expect(described_class.attempt_count(issue, first.continuation_request.evidence.fetch("source_revision"))).to eq(2)
      result.agent_run.update!(status: "failed", completed_at: Time.current,
        reconciliation: { "acceptance_audit_failure" => { "category" => "configuration_error" } })
      expect(described_class.call(issue:).code).to eq(:already_audited)
    end

    it "reports the memory increase while attempts remain and preserves the exhausted stop reason" do
      expect(described_class.retry_state(issue).code).to eq(:memory_capacity_recovered)
      project.update!(acceptance_audit_max_attempts: 1)
      expect(described_class.retry_state(issue).code).to eq(:authentication_or_configuration)
    end

    it "allows a later transient failure to retry through the shared mechanism" do
      recovered = described_class.call(issue:).agent_run
      recovered.update!(status: "failed", completed_at: 2.hours.ago,
        reconciliation: { "acceptance_audit_failure" => { "category" => "timeout" } })

      expect(described_class.call(issue:)).to be_scheduled
      expect(recovered.reload.status).to eq("retried")
      expect(first.reload.status).to eq("failed")
    end

    it "respects the evidence-generation budget" do
      project.update!(acceptance_audit_max_attempts: 1)
      expect(described_class.call(issue:).code).to eq(:retry_exhausted)
    end

    [ { "oom_killed" => "false", "termination_signal" => "9" }, { "memory_limit_bytes" => "unknown" },
      { "memory_limit_bytes" => 4.gigabytes.to_s } ].each do |override|
      context "with #{override}" do
        let(:attempt) { { "oom_killed" => "true", "memory_limit_bytes" => 1.gigabyte.to_s }.merge(override) }

        it "does not reopen admission without a confirmed increase" do
          expect(described_class.call(issue:).code).to eq(:already_audited)
        end
      end
    end
  end

  # @spec PARTIAL-CLOSEOUT-066
  context "when an earlier audit stopped before extracting its recorded scope" do
    let(:criteria) { Array.new(30) { |index| "Preserve obligation #{index}" } }
    let(:limit) { 10 }
    let(:first) { described_class.call(issue:).agent_run }

    before do
      recorded_inventory(criteria)
      first.update!(status: "failed", completed_at: Time.current, reconciliation: {
        "acceptance_audit_failure" => {
          "category" => "recorded_scope_exceeds_limit", "stage" => "inventory",
          "invalid_fields" => [ { "path" => "criteria.size", "actual" => criteria.size.to_s,
                                 "expected" => "at most #{limit} criteria per extraction" } ]
        }
      })
    end

    it "admits a fresh audit once the scope fits and retains the failed attempt" do
      result = described_class.call(issue:)

      expect(result).to be_scheduled
      expect(result.agent_run.goal).to eq("analyze_issue")
      expect(first.reload.status).to eq("failed")
      expect(described_class.attempt_count(issue, first.continuation_request.evidence.fetch("source_revision"))).to eq(2)

      result.agent_run.update!(status: "failed", completed_at: Time.current,
        reconciliation: { "acceptance_audit_failure" => { "category" => "configuration_error" } })
      expect(described_class.call(issue:).code).to eq(:already_audited)
    end

    it "reports that the recorded scope now fits" do
      expect(described_class.retry_state(issue).code).to eq(:scope_capacity_recovered)
    end

    it "honors backoff after a transient failure on the fresh audit" do
      recovered = described_class.call(issue:).agent_run
      recovered.update!(status: "failed", completed_at: Time.current,
        reconciliation: { "acceptance_audit_failure" => { "category" => "timeout" } })

      expect(described_class.call(issue:).code).to eq(:retry_backoff)
    end

    it "preserves the attempt budget" do
      project.update!(acceptance_audit_max_attempts: 1)
      expect(described_class.call(issue:).code).to eq(:retry_exhausted)
    end

    context "with scope still above the limit" do
      let(:criteria) { Array.new(33) { |index| "Preserve obligation #{index}" } }
      let(:limit) { 32 }

      it "keeps the failed audit stopped" do
        expect(described_class.call(issue:).code).to eq(:already_audited)
      end
    end
  end

  # @spec PARTIAL-CLOSEOUT-037
  it "queues one automatic report-only audit after merge and never repeats it for the same evidence" do
    first = described_class.call(issue:)

    expect(first.scheduled?).to be(true)
    expect(first.agent_run.goal).to eq("analyze_issue")
    expect(first.agent_run.auto_pick).to be(true)
    expect(first.agent_run.continuation_request.evidence["continuation_mode"]).to eq("acceptance_audit")

    first.agent_run.update!(status: "completed", completed_at: Time.current)
    second = described_class.call(issue:)

    expect(second.code).to eq(:already_audited)
    expect(issue.agent_runs.count).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-051
  it "refreshes a stale assessment through its own human prerequisite notification" do
    notification = human_prerequisite_notification

    result = described_class.call(issue:)

    expect(result).to be_scheduled
    expect(result.agent_run.goal).to eq("analyze_issue")
    expect(notification.reload).to have_attributes(resolved_at: nil, dismissed_at: nil)
  end

  # @spec PARTIAL-CLOSEOUT-037
  it "does not replace an operator's audit for the same evidence generation" do
    manual = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)
    manual.agent_run.update!(status: "completed", completed_at: Time.current)

    result = described_class.call(issue:)

    expect(result.code).to eq(:already_audited)
    expect(issue.agent_runs.count).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "audits again when approved issue intent changes without new source evidence" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "completed", completed_at: Time.current)
    issue.update!(body: "Updated acceptance criteria")

    second = described_class.call(issue:)

    expect(second).to be_scheduled
    expect(second.agent_run.continuation_request.evidence["intent_revision"])
      .to eq(PartialCloseouts::Assessment.intent_revision_for(issue))
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "uses a legacy audit's recorded intent when deciding whether to repeat it" do
    first = described_class.call(issue:)
    request = first.agent_run.continuation_request
    old_intent = request.evidence.fetch("intent_revision")
    request.update!(evidence: request.evidence.except("intent_revision"))
    inventory = [ { "id" => "delivery", "criterion" => "Delivered the source scope" } ]
    first.agent_run.update!(status: "completed", completed_at: Time.current,
      reconciliation: { "assessment" => { "source_revision" => request.evidence.fetch("source_revision"),
        "intent_revision" => old_intent, "criterion_inventory" => inventory,
        "criterion_inventory_source_revision" => old_intent,
        "criteria" => [ { "criterion" => "Delivered the source scope", "state" => "unknown" } ], "gaps" => [] } })

    expect(described_class.call(issue:).code).to eq(:assessment_current)

    issue.update!(body: "Changed acceptance criteria")
    expect(described_class.call(issue:)).to be_scheduled
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "refreshes a current assessment whose inventory lacks revision provenance" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "completed", completed_at: Time.current,
      reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(first.agent_run, {
        "criterion_inventory" => [ { "id" => "delivery", "criterion" => "Delivered the source scope" } ],
        "criteria" => [ { "criterion" => "Delivered the source scope", "state" => "satisfied" } ], "gaps" => []
      }) })

    expect(described_class.call(issue:)).to be_scheduled
  end

  # @spec PARTIAL-CLOSEOUT-037
  it "retries a transiently failed audit for the same evidence after backoff" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed", error_message: "Partial closeout assessment transport failed. Retry after runner recovery.", completed_at: 2.hours.ago)

    result = described_class.call(issue:)

    expect(result).to be_scheduled
    expect(issue.agent_runs.count).to eq(2)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "waits before retrying a transient failure" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed", error_message: "Partial closeout assessment timed out. Retry after runner recovery.", completed_at: Time.current)

    expect(described_class.call(issue:).code).to eq(:retry_backoff)
    expect(issue.agent_runs.count).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "retries a timed-out audit run after backoff" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "timeout", completed_at: 2.hours.ago)

    expect(described_class.call(issue:)).to be_scheduled
    expect(issue.agent_runs.count).to eq(2)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "uses the typed failure category for new audit attempts" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed", error_message: "Audit failed",
      reconciliation: { "acceptance_audit_failure" => { "category" => "transport_error" } }, completed_at: 2.hours.ago)

    expect(described_class.call(issue:)).to be_scheduled
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "retries a bounded invalid JSON audit after the transport is repaired" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed", error_message: "Partial closeout assessment returned invalid JSON.",
      reconciliation: { "acceptance_audit_failure" => { "category" => "invalid_json" } }, completed_at: 2.hours.ago)

    second = described_class.call(issue:)
    expect(second).to be_scheduled
    second.agent_run.update!(status: "failed", error_message: "Partial closeout assessment returned invalid JSON.",
      reconciliation: { "acceptance_audit_failure" => { "category" => "invalid_json" } }, completed_at: 2.hours.ago)

    third = described_class.call(issue:)
    expect(third).to be_scheduled
    third.agent_run.update!(status: "failed", error_message: "Partial closeout assessment returned invalid JSON.",
      reconciliation: { "acceptance_audit_failure" => { "category" => "invalid_json" } }, completed_at: 2.hours.ago)

    expect(described_class.call(issue:).code).to eq(:retry_exhausted)
    expect(issue.agent_runs.count).to eq(3)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "stops automatic retries after a bounded number of transient failures" do
    3.times do
      result = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)
      result.agent_run.update!(status: "failed", error_message: "Partial closeout assessment transport failed. Retry after runner recovery.", completed_at: 2.hours.ago)
    end

    expect(described_class.call(issue:).code).to eq(:retry_exhausted)
    expect(issue.agent_runs.count).to eq(3)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "bounds the retry budget per source revision when the approved intent keeps changing" do
    2.times do |index|
      result = described_class.call(issue:)
      result.agent_run.update!(status: "failed",
        error_message: "Partial closeout assessment transport failed. Retry after runner recovery.",
        completed_at: 2.hours.ago)
      issue.update!(body: "Changed acceptance criteria #{index}")
    end

    third = described_class.call(issue:)
    expect(third).to be_scheduled
    third.agent_run.update!(status: "failed",
      error_message: "Partial closeout assessment transport failed. Retry after runner recovery.",
      completed_at: 2.hours.ago)
    issue.update!(body: "Changed acceptance criteria again")

    expect(described_class.call(issue:).code).to eq(:retry_exhausted)
    expect(issue.agent_runs.count).to eq(3)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "retries an audit that failed on a Temporal activity timeout" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed", error_message: "Activity task timed out", completed_at: 2.hours.ago)

    expect(described_class.call(issue:)).to be_scheduled
    expect(issue.agent_runs.count).to eq(2)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "retries an audit that never reached a runner" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed", error_message: "providers exhausted", completed_at: 2.hours.ago)

    expect(described_class.call(issue:)).to be_scheduled
    expect(issue.agent_runs.count).to eq(2)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "does not automatically repeat a non-transient failure" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed", error_message: "Partial closeout assessment could not authenticate with the configured runner.", completed_at: 2.hours.ago)

    expect(described_class.call(issue:).code).to eq(:already_audited)
    expect(issue.agent_runs.count).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-037
  it "allows one new audit after a new merged PR changes the evidence generation" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "completed", completed_at: Time.current)
    create(:issue, :pull_request, project:, parent_issue: issue, github_number: 13,
      github_state: "closed", pr_review_phase: "merged")

    second = described_class.call(issue:)

    expect(second.scheduled?).to be(true)
    expect(second.agent_run.id).not_to eq(first.agent_run.id)
    expect(second.agent_run.continuation_request.evidence_digest)
      .not_to eq(first.agent_run.continuation_request.evidence_digest)
    expect(second.agent_run.continuation_request.evidence["source_revision"])
      .not_to eq(first.agent_run.continuation_request.evidence["source_revision"])
  end

  # @spec PARTIAL-CLOSEOUT-042
  it "allows one new audit when completed performance evidence changes the source revision" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "completed", completed_at: Time.current)
    first.agent_run.update!(reconciliation: {
      "technical_prerequisite_evidence" => { "recorded_at" => Time.current.iso8601, "status" => "completed" }
    })

    second = described_class.call(issue:)

    expect(second).to be_scheduled
    expect(second.agent_run.continuation_request.evidence_digest)
      .to eq(first.agent_run.continuation_request.evidence_digest)
    expect(second.agent_run.continuation_request.evidence["source_revision"])
      .not_to eq(first.agent_run.continuation_request.evidence["source_revision"])
  end

  # @spec TRUSTED-MEASUREMENTS-006
  it "allows one new audit when trusted measurement evidence changes without another merged PR" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "completed", completed_at: Time.current)
    create(:trusted_measurement_attempt, :succeeded, project:, issue:)

    second = described_class.call(issue:)

    expect(second.scheduled?).to be(true)
    expect(second.agent_run.id).not_to eq(first.agent_run.id)
    expect(second.agent_run.continuation_request.evidence_digest)
      .to eq(PartialCloseouts::Assessment.source_revision_for(issue))
  end

  # @spec TRUSTED-MEASUREMENTS-006
  it "does not repeat an audit when only the measurement execution timestamp changes" do
    attempt = create(:trusted_measurement_attempt, :succeeded, project:, issue:)
    first = described_class.call(issue:)
    first.agent_run.update!(status: "completed", completed_at: Time.current)

    attempt.update!(executed_at: 1.hour.from_now)
    second = described_class.call(issue:)

    expect(second.code).to eq(:already_audited)
    expect(issue.agent_runs.count).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-037
  it "keeps a dependency-held closeout for an operator" do
    dependency = create(:issue, project:, github_state: "open", paid_state: "new")
    create(:issue_dependency, issue:, depends_on_issue: dependency)

    result = described_class.call(issue:)

    expect(result.code).to eq(:blocked)
    expect(issue.agent_runs).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-037
  it "does not bypass disabled auto-pick" do
    project.update!(auto_pick_enabled: false)

    result = described_class.call(issue:)

    expect(result.code).to eq(:automation_disabled)
    expect(issue.agent_runs).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-056
  it "claims the retry through the shared mechanism and marks the failed attempt retried" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed",
      error_message: "Partial closeout assessment transport failed. Retry after runner recovery.", completed_at: 2.hours.ago)

    result = described_class.call(issue:)

    expect(result).to be_scheduled
    expect(first.agent_run.reload.status).to eq("retried")
    expect(result.agent_run.continuation_request.evidence["source_revision"])
      .to eq(first.agent_run.continuation_request.evidence["source_revision"])
    expect(result.agent_run.external_metadata[AgentRun::ACCEPTANCE_AUDIT_RETRY_PARENT_METADATA_KEY])
      .to eq(first.agent_run.id)
    expect(issue.agent_runs.count).to eq(2)
  end

  # @spec PARTIAL-CLOSEOUT-056
  it "arms one delayed retry job while the backoff window is open" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed",
      error_message: "Partial closeout assessment transport failed. Retry after runner recovery.", completed_at: Time.current)

    expect {
      expect(described_class.call(issue:).code).to eq(:retry_backoff)
    }.to have_enqueued_job(AcceptanceAuditRetryJob).with(first.agent_run.id, 2)

    expect(issue.agent_runs.count).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-056
  it "does not arm a delayed retry once the attempt budget is exhausted" do
    3.times do
      result = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)
      result.agent_run.update!(status: "failed",
        error_message: "Partial closeout assessment transport failed.", completed_at: 2.hours.ago)
    end

    expect {
      expect(described_class.call(issue:).code).to eq(:retry_exhausted)
    }.not_to have_enqueued_job(AcceptanceAuditRetryJob)
  end

  # @spec PARTIAL-CLOSEOUT-058
  it "exhausts malformed-assessment recovery without creating another audit" do
    3.times do
      result = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)
      result.agent_run.update!(status: "failed", completed_at: 2.hours.ago,
        reconciliation: { "acceptance_audit_failure" => { "category" => "invalid_assessment" } })
    end

    expect(described_class.call(issue:).code).to eq(:retry_exhausted)
    expect(issue.agent_runs.count).to eq(3)
  end

  # @spec PARTIAL-CLOSEOUT-056
  it "reports retry-exhaustion state with its reason for the Inbox" do
    3.times do
      result = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)
      result.agent_run.update!(status: "failed",
        error_message: "Partial closeout assessment transport failed.", completed_at: 2.hours.ago)
    end

    state = described_class.retry_state(issue)

    expect(state.code).to eq(:retry_exhausted)
    expect(state.attempts).to eq(3)
    expect(state.max_attempts).to eq(3)
  end

  # @spec PARTIAL-CLOSEOUT-070
  describe "pre-start authorization deferrals" do
    before do
      FeatureFlags.enable!(:automation_phases, project:)
      configure_audit_phases(preparation: true)
    end

    def configure_audit_phases(preparation:)
      project.update!(Automation::PhaseSettings::SETTINGS_KEY => {
        Automation::PhaseSettings::PHASES_KEY => {
          "issue_preparation" => preparation, "coding" => true, "merge" => true
        }
      })
    end

    def delegate_closure
      FeatureFlags.enable!(:project_delegation, project:)
      create(:project_delegation_posture, project:, selected_by: owner)
    end

    def cancelled_audit(system_deferral: true, started: false)
      run = Issues::RequestAcceptanceAudit.call(issue:, actor: owner, origin: :automatic).agent_run
      metadata = system_deferral ? { AgentRun::AUTHORIZATION_WITHDRAWN_METADATA_KEY => true } : {}
      run.update!(status: "cancelled", completed_at: 1.hour.ago,
        started_at: started ? 2.hours.ago : nil, external_metadata: metadata)
      run
    end

    # @spec PARTIAL-CLOSEOUT-070
    def legacy_phase_deferral(started: false)
      old = cancelled_audit(system_deferral: false, started:)
      old.update!(error_message: "Authorization for analyze_issue was withdrawn before the run started " \
        "(phase_disabled); it will be re-seeded when the phase permits it again")
      old
    end

    it "recovers the pre-marker system cancellation under current delegated authority" do
      delegate_closure
      configure_audit_phases(preparation: false)
      old = legacy_phase_deferral
      historical = old.attributes
      request = old.continuation_request
      expect(described_class.retry_state(issue)).to be_nil

      result = described_class.call(issue:)

      expect(result).to be_scheduled
      expect(result.agent_run.id).not_to eq(old.id)
      expect(result.agent_run.continuation_request.evidence.fetch("closeout_policy_signature"))
        .to eq(Issues::AutoResolveCloseout.authority_signature(issue))
      expect(old.reload.attributes).to eq(historical)
      expect(request.reload.status).to eq("consumed")
    end

    it "does not recover a pre-marker cancellation after execution started" do
      legacy_phase_deferral(started: true)

      expect(described_class.call(issue:).code).to eq(:already_audited)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "does not recover a manual cancellation even with the historical system message" do
      old = legacy_phase_deferral
      old.update!(trigger_type: "manual")

      expect(described_class.call(issue:).code).to eq(:already_audited)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "does not infer a system deferral from similar cancellation prose" do
      old = legacy_phase_deferral
      old.update!(error_message: old.error_message + " (operator cancelled)")

      expect(described_class.call(issue:).code).to eq(:already_audited)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "keeps legacy deferrals inside the same source-generation attempt budget" do
      3.times { legacy_phase_deferral }

      expect(described_class.call(issue:).code).to eq(:retry_exhausted)
      expect(described_class.retry_state(issue).code).to eq(:retry_exhausted)
      expect(issue.agent_runs.count).to eq(3)
    end

    it "does not recover a legacy delegated cancellation after closure authority is revoked" do
      delegate_closure
      legacy_phase_deferral
      project.delegation_posture.update!(level: "conservative", revision: 2, enabled_action_classes: [])

      expect(described_class.call(issue:).code).to eq(:closure_authority_withdrawn)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "recovers a delegated deferral without enabling issue preparation or reviving history" do
      delegate_closure
      configure_audit_phases(preparation: false)
      old = cancelled_audit
      request = old.continuation_request

      result = described_class.call(issue:)

      expect(result).to be_scheduled
      expect(result.agent_run).to have_attributes(goal: "analyze_issue", trigger_type: "automatic")
      expect(result.agent_run.continuation_request.evidence).to include(request.evidence)
      expect(old.reload.status).to eq("cancelled")
      expect(request.reload.status).to eq("consumed")
      expect(Automation::PhaseSettings.call(project).phase_enabled?("issue_preparation")).to be(false)
    end

    it "recovers a nondelegated deferral under its enabled issue-preparation policy" do
      old = cancelled_audit

      result = described_class.call(issue:)

      expect(result).to be_scheduled
      expect(result.agent_run.id).not_to eq(old.id)
      expect(result.agent_run.continuation_request.evidence["closeout_policy_signature"]).to be_nil
      expect(old.reload.status).to eq("cancelled")
    end

    it "keeps a recoverable deferral out of the terminal retry state" do
      cancelled_audit

      expect(described_class.retry_state(issue)).to be_nil
    end

    it "reports a disabled preparation phase rather than a nonexistent closure withdrawal" do
      cancelled_audit
      configure_audit_phases(preparation: false)

      expect(described_class.call(issue:).code).to eq(:phase_disabled)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "keeps a revoked captured closure authority blocked" do
      delegate_closure
      old = cancelled_audit
      project.delegation_posture.update!(level: "conservative", revision: 2, enabled_action_classes: [])

      expect(described_class.call(issue:).code).to eq(:closure_authority_withdrawn)
      expect(issue.agent_runs.count).to eq(1)
      expect(old.reload.status).to eq("cancelled")
    end

    it "captures restored delegation in a fresh audit without reviving the cancelled request" do
      delegate_closure
      old = cancelled_audit
      posture = project.delegation_posture
      selected = posture.attributes.slice("level", "enabled_action_classes")
      posture.update!(level: "conservative", revision: 2, enabled_action_classes: [])
      expect(described_class.call(issue:).code).to eq(:closure_authority_withdrawn)
      posture.update!(selected.merge("revision" => 3))

      result = described_class.call(issue:)

      expect(result).to be_scheduled
      signature = result.agent_run.continuation_request.evidence.fetch("closeout_policy_signature")
      expect(signature).to eq(Issues::AutoResolveCloseout.authority_signature(issue))
      expect(signature).not_to eq(old.continuation_request.evidence.fetch("closeout_policy_signature"))
      expect(old.reload.status).to eq("cancelled")
      expect(old.continuation_request.reload.status).to eq("consumed")
    end

    it "does not revive an operator cancellation without the system marker" do
      cancelled_audit(system_deferral: false)

      expect(described_class.call(issue:).code).to eq(:already_audited)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "does not revive a marked cancellation after execution started" do
      cancelled_audit(started: true)

      expect(described_class.call(issue:).code).to eq(:already_audited)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "keeps pre-start deferrals inside the existing source-generation attempt budget" do
      3.times { cancelled_audit }

      expect(described_class.call(issue:).code).to eq(:retry_exhausted)
      expect(described_class.retry_state(issue).code).to eq(:retry_exhausted)
      expect(issue.agent_runs.count).to eq(3)
      expect(issue.agent_runs.pluck(:status)).to all(eq("cancelled"))
    end

    it "does not admit another successor while the recovered audit remains queued" do
      delegate_closure
      cancelled_audit
      first = described_class.call(issue:)

      second = described_class.call(issue:)

      expect(first).to be_scheduled
      expect(second).not_to be_scheduled
      expect(issue.agent_runs.where(status: "queued").count).to eq(1)
      expect(IssueContinuationRequest.where(issue:, status: "queued").count).to eq(1)
    end

    it "captures newly delegated authority instead of upgrading the old nondelegated request" do
      old = cancelled_audit
      delegate_closure
      configure_audit_phases(preparation: false)

      result = described_class.call(issue:)

      expect(result).to be_scheduled
      expect(result.agent_run.continuation_request.evidence.fetch("closeout_policy_signature"))
        .to eq(Issues::AutoResolveCloseout.authority_signature(issue))
      expect(old.continuation_request.evidence.fetch("closeout_policy_signature")).to be_nil
      expect(old.reload.status).to eq("cancelled")
      expect(old.continuation_request.reload.status).to eq("consumed")
    end
  end

  # @spec PARTIAL-CLOSEOUT-056
  it "reports a deterministic failure as the retry state's reason" do
    first = described_class.call(issue:)
    first.agent_run.update!(status: "failed",
      error_message: "Partial closeout assessment could not authenticate with the configured runner.",
      reconciliation: { "acceptance_audit_failure" => { "category" => "authentication_unavailable" } },
      completed_at: 2.hours.ago)

    expect(described_class.retry_state(issue).code).to eq(:authentication_or_configuration)
  end

  # @spec PARTIAL-CLOSEOUT-071
  describe "a recovered bounded audit input" do
    let(:merged_pr) { Issue.find_by(project_id: project.id, github_number: 12, is_pull_request: true) }

    before { merged_pr.update!(body: "a" * 6_357) }

    def record_incomplete_input!
      record_incomplete_input_assessment!(project:, issue:)
    end

    it "admits one bounded assessment for the recovered input" do
      record_incomplete_input!

      result = described_class.call(issue:)

      expect(result).to be_scheduled
      expect(result.agent_run.goal).to eq("analyze_issue")
      expect(result.agent_run.continuation_request.evidence["recovered_input"]).to include(
        "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "previous_reasons" => [ "merged_pr_body_truncated" ],
        "pr_numbers" => [ 12 ]
      )
    end

    it "does not admit another assessment once the recovered audit reported a complete input" do
      record_incomplete_input!
      first = described_class.call(issue:)
      first.agent_run.update!(status: "completed", completed_at: Time.current)
      record_complete_input_assessment!(project:, issue:)

      expect(described_class.call(issue:).code).to eq(:assessment_current)
      expect(issue.agent_runs.count).to eq(3)
    end

    it "does not admit a recovery while the description is still truncated" do
      merged_pr.update!(body: "a" * 72_001)
      record_incomplete_input!

      expect(described_class.call(issue:).code).to eq(:assessment_current)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "admits an ordinary audit when a stale source remains incomplete" do
      record_incomplete_input!
      merged_pr.update!(body: "a" * 72_001)

      result = described_class.call(issue:)

      expect(result).to be_scheduled
      expect(result.agent_run.continuation_request.evidence).not_to have_key("recovered_input")
    end

    it "keeps one recovery when an operator request and the sweep race" do
      record_incomplete_input!
      operator = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)

      result = described_class.call(issue:)

      expect(operator).to be_success
      expect(result).not_to be_scheduled
      expect(issue.agent_runs.count).to eq(2)
      expect(IssueContinuationRequest.where(issue:, status: "queued").count).to eq(1)
    end

    it "stops with an exhausted attempt budget instead of a new recovery" do
      3.times do
        attempt = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)
        attempt.agent_run.update!(status: "failed", error_message: "Partial closeout assessment transport failed.",
          completed_at: 2.hours.ago)
      end
      record_incomplete_input!

      expect(described_class.call(issue:).code).to eq(:retry_exhausted)
      expect(issue.agent_runs.count).to eq(4)
    end
  end
end
