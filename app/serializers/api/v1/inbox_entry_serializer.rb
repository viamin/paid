# frozen_string_literal: true

module Api
  module V1
    # @spec MOBILE-API-006 OPERATOR-INBOX-027
    # Exceeds the ~100-line class target deliberately: one small payload
    # method per Inbox::Queue::KINDS kind keeps each branch readable, and
    # splitting them into per-kind classes would scatter the `oneOf`
    # dispatch this spec requires across a dozen single-method files.
    class InboxEntrySerializer
      FINDING_EVIDENCE_LIMIT = 20
      KIND_DETAIL_CONTRACT = {
        Inbox::Queue::CLARIFYING_QUESTIONS_KIND => :questions,
        Inbox::Queue::PLAN_REVIEW_KIND => :tasks,
        Inbox::Queue::MERGE_APPROVAL_KIND => :guidance,
        Inbox::Queue::ACTION_REQUIRED_KIND => :remediation_steps,
        Inbox::Queue::ESCALATED_PR_KIND => :escalation,
        Inbox::Queue::MANUAL_REVIEW_KIND => :manual_review,
        Inbox::Queue::INTENT_CONFORMANCE_KIND => :intent_conformance,
        Inbox::Queue::FEATURE_DECISION_KIND => :feature_decision,
        Inbox::Queue::RETRY_LIMITED_KIND => :retry_status,
        Inbox::Queue::CHANGE_INTENT_DRAFT_KIND => :change_intent,
        Inbox::Queue::PARTIAL_CLOSEOUT_KIND => :unresolved_prerequisites,
        Inbox::Queue::TEST_REVIEW_PENDING_KIND => :common_fields_only,
        Inbox::Queue::PROJECT_SETUP_PENDING_KIND => :tasks,
        Inbox::Queue::TRACEABILITY_GAP_KIND => :traceability_evidence,
        Inbox::Queue::LAYERED_VERIFICATION_FINDING_KIND => :verification_evidence,
        Inbox::Queue::DEPENDENCY_CYCLE_KIND => :dependency_cycle
      }.freeze

      def self.render(entry, user: nil, history_limit: nil, history_cursor: nil)
        new(entry, user:, history_limit:, history_cursor:).render
      end

      def self.render_list(entry)
        new(entry).render_list
      end

      def self.render_list_page(entries)
        Inbox::GoalContext.preload(entries:)
        issues = entries.filter_map do |entry|
          entry.issue if entry.partial_closeout? && entry.issue && entry.tasks.first.to_s.match?(/\A#\d+\z/)
        end
        if issues.any?
          ActiveRecord::Associations::Preloader.new(
            records: issues, associations: { issue_dependencies: :depends_on_issue }
          ).call
        end
        entries.map { |entry| render_list(entry) }
      end

      def initialize(entry, user: nil, history_limit: nil, history_cursor: nil)
        @entry = entry
        @user = user
        @history_limit = history_limit
        @history_cursor = history_cursor
      end

      def render
        common_fields.merge(kind_payload).merge(progress_payload).merge(history_payload).merge(workflow_payload)
      end

      def render_list
        common_fields.merge(list_kind_payload)
      end

      private

      attr_reader :entry, :history_cursor, :history_limit, :user

      def common_fields
        {
          id: entry.id,
          kind: entry.kind,
          waiting_since: entry.waiting_since&.iso8601,
          project: project,
          title: entry.title,
          summary: entry.summary,
          action_url: entry.action_url,
          decision_brief: Inbox::DecisionBrief.call(entry:).to_h
        }
      end

      def project
        return unless entry.project

        { id: entry.project.id, owner: entry.project.owner, repo: entry.project.repo, name: entry.project.full_name }
      end

      # Deliberately absent from render_list: resolving a lifecycle projection
      # may load feature and run evidence, which belongs only to the selected
      # detail item.
      def progress_payload
        return {} unless entry.issue

        { progress: Inbox::ProgressProjection.call(issue: entry.issue).to_h }
      end

      # @spec OPERATOR-INBOX-024
      def workflow_payload
        return {} unless entry.workflow_milestones?

        { workflow: entry.workflow_milestones }
      end

      # @spec OPERATOR-INBOX-022
      def history_payload
        history = Inbox::ActionHistory.call(entry:, user:, limit: history_limit || Inbox::ActionHistory::DEFAULT_LIMIT,
          before: history_cursor)
        {
          history: history.events.map { |event|
            { id: event.id, action: event.action, actor: event.actor, source: event.source, result: event.result,
              occurred_at: event.occurred_at.iso8601, revision: event.revision, evidence_url: event.evidence_url }
          },
          history_incomplete: history.incomplete,
          history_next_cursor: history.next_cursor
        }
      end

      # One branch per Inbox::Queue::KINDS kind, keyed on each entry's actual
      # `record` type rather than the two fields (`questions`/`tasks`) every
      # kind happens to carry on the struct — those are empty for most kinds,
      # so a flat merge was silently dropping the kind-specific detail (e.g.
      # escalated_pr's blocker counters) that only `entry.record` holds.
      def kind_payload
        case entry.kind
        when Inbox::Queue::CLARIFYING_QUESTIONS_KIND
          { questions: question_texts }
        when Inbox::Queue::PLAN_REVIEW_KIND then { tasks: entry.tasks }
        when Inbox::Queue::MERGE_APPROVAL_KIND then merge_approval_payload
        when Inbox::Queue::ACTION_REQUIRED_KIND then { remediation_steps: entry.tasks }
        when Inbox::Queue::ESCALATED_PR_KIND then escalated_pr_payload
        when Inbox::Queue::MANUAL_REVIEW_KIND then manual_review_payload
        when Inbox::Queue::INTENT_CONFORMANCE_KIND then intent_conformance_payload
        when Inbox::Queue::FEATURE_DECISION_KIND then feature_decision_payload
        when Inbox::Queue::RETRY_LIMITED_KIND then retry_limited_payload
        when Inbox::Queue::CHANGE_INTENT_DRAFT_KIND then change_intent_draft_payload
        when Inbox::Queue::PARTIAL_CLOSEOUT_KIND then { unresolved_prerequisites: entry.tasks }
        when Inbox::Queue::TEST_REVIEW_PENDING_KIND then {}
        when Inbox::Queue::PROJECT_SETUP_PENDING_KIND then { tasks: entry.tasks }
        when Inbox::Queue::TRACEABILITY_GAP_KIND then traceability_gap_payload
        when Inbox::Queue::LAYERED_VERIFICATION_FINDING_KIND then layered_verification_finding_payload
        when Inbox::Queue::DEPENDENCY_CYCLE_KIND then dependency_cycle_payload
        else
          raise ArgumentError, "Unknown inbox entry kind: #{entry.kind}"
        end
      end

      # @spec AUTO-PICK-QUEUE-015 AUTO-PICK-QUEUE-016 AUTO-PICK-QUEUE-020
      def dependency_cycle_payload
        dependency_cycle_list_payload.merge(analysis_run: cycle_analysis_run_payload(entry.record))
      end

      # @spec LAYERED-VERIFY-015 MCP-INBOX-TOOLS-002 MOBILE-API-008
      # The selected-detail projection intentionally exposes only retained,
      # bounded review evidence. It never serializes the finding, obligation,
      # check-result models, or their recorder/agent metadata wholesale.
      def layered_verification_finding_payload
        finding = entry.record
        {
          obligation: layered_verification_obligation_payload(finding.obligation),
          audit: layered_verification_audit_payload(finding),
          source_passages: Array(finding.source_passages).first(FINDING_EVIDENCE_LIMIT),
          observed_behavior: finding.observed_behavior,
          check_limitations: Array(finding.check_limitations).first(FINDING_EVIDENCE_LIMIT),
          decision: layered_verification_decision_payload(finding),
          supported_actions: layered_verification_supported_actions(finding),
          contributing_check_results: layered_verification_check_results(finding)
        }
      end

      def layered_verification_obligation_payload(obligation)
        {
          external_identity: obligation.external_identity, framework: obligation.framework,
          scope_description: obligation.scope_description, approval_state: obligation.approval_state,
          source_revision: obligation.external_revision,
          approved_revision_reference: obligation.approved_revision_reference,
          canonical_source_path: obligation.canonical_source_path
        }
      end

      def layered_verification_audit_payload(finding)
        { id: finding.agent_run_id,
          target_revision: finding.agent_run.external_metadata.dig("layered_verification", "target_revision") }
      end

      def layered_verification_decision_payload(finding)
        decision = finding.decision
        { question: decision["question"], consequences: Array(decision["consequences"]).first(FINDING_EVIDENCE_LIMIT) }
      end

      def layered_verification_supported_actions(finding)
        Array(finding.decision["options"]).intersection(Inbox::DecideLayeredVerificationFinding::ACTIONS)
      end

      def layered_verification_check_results(finding)
        LayeredVerificationCheckResult.where(id: layered_verification_check_result_ids(finding), obligation: finding.obligation)
          .order(:id).limit(FINDING_EVIDENCE_LIMIT).map { |result| layered_verification_check_result_payload(result, finding) }
      end

      def layered_verification_check_result_ids(finding)
        observation_ids = Array(finding.observations).flat_map { |observation| Array(observation["check_result_ids"]) }
        observed_ids = finding.observed_behavior.is_a?(Hash) ? Array(finding.observed_behavior["check_results"]) : []
        observation_ids + observed_ids
      end

      def layered_verification_check_result_payload(result, finding)
        {
          id: result.id, producer: result.producer, execution_state: result.execution_state,
          obligation_coverage: result.obligation_coverage, input_revision: result.input_revision,
          freshness: layered_verification_freshness(result, finding), limitations: result.limitations,
          evidence_ref: result.evidence_ref, evidence_summary: result.evidence_summary
        }
      end

      def layered_verification_freshness(result, finding)
        revisions = result.input_revision.values.map(&:to_s)
        revisions.include?(finding.agent_run.external_metadata.dig("layered_verification", "target_revision").to_s) ?
          "matches_audit_revision" : "does_not_match_audit_revision"
      end

      def dependency_cycle_list_payload
        cycle = entry.record
        {
          cycle_path: cycle.path.map { |issue| dependency_cycle_issue_payload(issue, cycle) },
          cycle_edges: cycle.path_edges.each_with_index.map do |edge, index|
            dependency_cycle_edge_payload(edge, cycle.path[index], cycle.path[index + 1], cycle)
          end,
          downstream_issues_held: cycle.downstream_issues.size,
          graph_revision: cycle.graph_revision
        }
      end

      def cycle_analysis_run_payload(cycle)
        run = cycle.project.agent_runs.for_cycle_analysis_fingerprint(cycle.fingerprint)
          .where(goal: AgentRun::CYCLE_ANALYSIS_GOAL)
          .order(created_at: :desc).first
        return unless run

        result = run.verification_result.fetch(CycleAnalyses::RESULT_KEY, {})
        { id: run.id, status: run.status, graph_revision: run.external_metadata.dig(CycleAnalyses::METADATA_KEY, "graph_revision"),
          stale: run.external_metadata.dig(CycleAnalyses::METADATA_KEY, "occurrence") != cycle.occurrence,
          recommendation: result["recommendation"], coverage: result["coverage"], repair: result["repair"] }
      end

      def dependency_cycle_edge_payload(edge, from, to, cycle)
        {
          from: dependency_cycle_issue_payload(from, cycle),
          to: dependency_cycle_issue_payload(to, cycle),
          declaration_source: edge.declaration_source,
          declaration_url: edge.declaration_url
        }
      end

      # Title, labels, and (when authorized) umbrella context for one cycle
      # path/edge node, so API and agent clients see the same declaration
      # context the Inbox detail pane renders.
      def dependency_cycle_issue_payload(issue, cycle)
        {
          project: issue.project.full_name, number: issue.github_number, url: issue.github_url,
          title: issue.title, labels: issue.labels, parent: dependency_cycle_parent_payload(cycle.umbrella_for(issue))
        }
      end

      def dependency_cycle_parent_payload(parent)
        return nil unless parent

        { project: parent.project.full_name, number: parent.github_number, url: parent.github_url, title: parent.title }
      end

      def list_kind_payload
        return manual_review_list_payload if entry.manual_review?
        return {} if entry.layered_verification_finding?
        return dependency_cycle_list_payload if entry.kind == Inbox::Queue::DEPENDENCY_CYCLE_KIND

        kind_payload
      end

      # The queue carries the normalized guidance computed from the persisted
      # assessment, so API clients do not have to infer policy from copy.
      def merge_approval_payload
        { blockers: entry.guidance&.fetch(:blockers, []) || [], guidance: entry.guidance }
      end

      # entry.record is Inbox::EscalatedPullRequests::Entry (see
      # app/services/inbox/escalated_pull_requests.rb) — the reason,
      # tripped counters, last-progress timestamp, and operator-pause state
      # the web detail pane renders.
      def escalated_pr_payload
        blocked = entry.record
        {
          reason: blocked.reason,
          counters: blocked.counters.map { |counter| { name: counter.name, value: counter.value, limit: counter.limit } },
          last_progress_at: blocked.last_progress_at&.iso8601,
          operator_paused: blocked.operator_paused
        }
      end

      def manual_review_payload
        { questions: question_texts, comment_url: entry.manual_review_comment_url,
          technical_recovery: technical_recovery_payload }
      end

      def technical_recovery_payload
        recovery = entry.manual_review_recovery
        return unless recovery&.create_pr?

        { pull_request_number: recovery.pull_request.github_number,
          head_sha: recovery.pull_request.last_scanned_head_sha,
          stop_reason: recovery.stop_reason,
          release_condition: recovery.release_condition,
          agent_run_id: recovery.current_run.id,
          agent_run_status: recovery.current_run.status }
      end

      def manual_review_list_payload
        { questions: question_texts }
      end

      def question_texts
        ClarifyingQuestions::QuestionPayload.submission_texts(entry.questions)
      end

      # entry.record is Inbox::IntentConformance::Snapshot, already carrying
      # the verdict and decisions computed when the queue was built.
      def intent_conformance_payload
        snapshot = entry.record
        {
          verdict: intent_conformance_verdict_payload(snapshot.verdict),
          latest_decision: intent_conformance_decision_payload(snapshot.latest_decision)
        }
      end

      def intent_conformance_verdict_payload(verdict)
        return nil unless verdict

        {
          outcome: verdict.outcome,
          reasoning_summary: verdict.reasoning_summary,
          cited_claims: verdict.cited_claims,
          cited_diff_locations: verdict.cited_diff_locations,
          pr_head_sha: verdict.pr_head_sha,
          approved_design_revision: verdict.approved_design_revision
        }
      end

      def intent_conformance_decision_payload(decision)
        return nil unless decision

        { action: decision.action, reason: decision.reason, created_at: decision.created_at&.iso8601 }
      end

      # entry.record is the FeatureIntent itself. Inbox::Queue preloads every
      # association consumed below, so payload projection stays in memory.
      def feature_decision_payload
        readiness = Inbox::FeatureDecisionReadiness.call(feature_intent: entry.record)
        context = Inbox::FeatureDecisionContext.call(feature_intent: entry.record, readiness:)
        {
          delivery_policy: entry.record.delivery_policy,
          ready: readiness.ready?,
          blockers: readiness.blockers.map { |blocker| { code: blocker.code, message: blocker.message } },
          human_actions: readiness.human_actions.map { |action| { kind: action.kind, message: action.message } },
          decisions: context.decisions.map(&:to_h),
          intent_checkpoints: context.checkpoints.map(&:to_h),
          affected_tasks: context.tasks.map(&:to_h),
          design_revisions: context.design_revisions.map(&:to_h)
        }
      end

      def retry_limited_payload
        issue = entry.issue
        {
          push_permission_abandoned: issue.push_permission_abandoned?,
          return_count: issue.runner_retry_abandonment_count.to_i - 1
        }
      end

      def change_intent_draft_payload
        change_intent = entry.record
        {
          intent: change_intent.intent,
          behavior: change_intent.behavior,
          constraints: change_intent.constraints,
          decisions_made: change_intent.decisions_made,
          requested_changes_reason: change_intent.requested_changes_reason
        }
      end

      # @spec DESIGN-RECONCILIATION-001
      def traceability_gap_payload
        finding = entry.record
        action = if finding.semantic_assessment_unavailable?
          "Record an explicit owner or disposition while retrying semantic assessment."
        elsif finding.unverifiable?
          "Restore coverage access and recheck."
        else
          "Record an explicit owner or disposition."
        end
        {
          artifact_path: finding.artifact_path,
          revision: finding.revision,
          state: finding.state,
          evidence: finding.evidence,
          covered_at: finding.covered_at.iso8601,
          recommended_action: action
        }
      end
    end
  end
end
