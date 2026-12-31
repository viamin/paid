# frozen_string_literal: true

require "rails_helper"

# Raised by `assert_navigation_intent!` when an inbox detail partial renders
# an `<a>` or `<form>` that does not declare explicit Turbo navigation intent.
# Top-level so RSpec can resolve it from example bodies.
InboxNavigationIntentViolation = Class.new(StandardError)

# Names of embedded Turbo flows that intentionally render inside the
# `inbox-detail` frame (i.e. are exempt from `data-turbo-frame="_top"`).
# Adding a new flow here is a deliberate, reviewed opt-in keyed by name —
# `assert_navigation_intent!` rejects any unknown
# `data-turbo-frame-spec-whitelist` value, so a contributor cannot bypass the
# guard by typing a one-off string with no name to grep for (see #4502).
# No `<a>` currently uses this whitelist; the anchor check is wired up too
# for defense in depth (a future reviewer may introduce one and inherit
# the same name-pinning guarantee).
INBOX_DETAIL_WHITELISTED_EMBEDDED_FLOWS = %w[answer-in-chat].freeze

# Stand-in for the notification the action-required partial reads. It carries
# the recovery flag the partial consults to label the run-recovery link and to
# offer the unpause action.
INBOX_DETAIL_NOTIFICATION_STUB = Struct.new(:description, :subject, :agent_run_recovery, keyword_init: true) do
  def agent_run_recovery? = agent_run_recovery
end

# Inbox kinds this spec walks. Each per-kind context below registers the kind
# it covers, and the "coverage canary" holds the registry to
# `Inbox::Queue::KINDS` — so adding a kind without adding a context fails CI
# instead of quietly leaving the new partial's actions unguarded (see #4502).
# Top-level so the canary examples can read it from their example bodies.
INBOX_DETAIL_GUARDED_KINDS = []

# @spec INBOX-NAV-INTENT-001
# Turbo "Content missing" bugs in inbox detail panes keep recurring (#3922,
# #3822, #4031, #4500, #4501) because each new inbox kind must remember to opt
# its actions out of the `inbox-detail` frame. Fix them one button at a time
# no longer — this guard fails CI whenever an inbox detail action navigates
# the frame unintentionally. Every internal `<a>` and `<form>` in the
# rendered detail pane must satisfy exactly one of:
#
# 1. Intentional full navigation — carries `data-turbo-frame="_top"` on the
#    `<a>` itself, or on the `<form>` for `button_to`/`form_with` submissions.
# 2. External link — absolute external URL with `target="_blank"` (and a
#    `rel="noopener noreferrer"`).
# 3. Explicitly whitelisted embedded flow — recognized by the guard via a
#    `data-turbo-frame-spec-whitelist` marker so future embedded Turbo
#    affordances (e.g. "Answer in chat" in `_inbox_detail_clarifying_questions`)
#    opt in deliberately, by name (the name must also appear in
#    `INBOX_DETAIL_WHITELISTED_EMBEDDED_FLOWS`), with a comment in the partial
#    explaining why.
#
# Renders every inbox kind dispatched by `app/views/dashboard/_inbox_detail.html.erb`
# so new kinds inherit the guard automatically — no per-kind opt-in. That
# inheritance is *enforced*, not aspirational: the "coverage canary" contexts at
# the bottom fail CI when `Inbox::Queue::KINDS` and this spec's per-kind
# contexts drift apart, or when the dispatcher stops rendering a kind's
# matching detail partial (which would silently fall through to `plan_review`).
#
# The negative test at the bottom (`intentionally nonconforming action`) proves
# the guard bites by rendering a kind with a deliberately nonconforming link
# and expecting the assertion to fire.
RSpec.describe "dashboard inbox detail navigation intent", type: :view do
  let(:account) { TenantContext.with_system_access { create(:account) } }
  let(:owner) { TenantContext.with_system_access { create(:user, :owner, account: account) } }
  let(:project) do
    TenantContext.with_system_access do
      create(:project, account: account, created_by: owner, owner: "acme", repo: "alpha",
        auto_pick_enabled: true, active: true)
    end
  end

  # Build an Entry struct shape (matches Inbox::Queue::Entry) without dragging
  # the queue's full filter pipeline into the view spec; this still exercises
  # the per-partial conditional branches the audit identified
  # (`action_url` present vs. issue vs. agent-run subject, etc.).
  let(:entry_issue) do
    TenantContext.with_system_access do
      create(:issue, project: project, github_number: 7)
    end
  end

  let(:build_entry) do
    ->(kind, **overrides) do
      defaults = {
        id: "#{kind}:1",
        kind: kind,
        project: project,
        issue: entry_issue,
        record: nil,
        waiting_since: nil,
        questions: [],
        tasks: [],
        summary_text: nil,
        title_text: nil,
        action_url: nil,
        guidance: nil,
        closeout_status: nil
      }
      Inbox::Queue::Entry.new(defaults.merge(overrides))
    end
  end

  # Path stubs the partials can depend on without needing the real router.
  # Anything new a partial introduces elsewhere should be added here; failing
  # the route lookup at view time is louder than failing the navigation check.
  before do
    captured_owner = owner
    view.define_singleton_method(:current_user) { captured_owner }
    allow(view).to receive_messages(inbox_query_params: { project_id: project.id, kind: nil, sort: nil }, inbox_path: "/inbox", inbox_interactive_chat_path: "/inbox/chat", project_agent_run_path: "/projects/1/agent_runs/1", project_agent_runs_path: "/projects/1/agent_runs", project_intent_conformance_decisions_path: "/projects/1/intent_conformance_decisions", project_issue_clarifying_questions_chat_path: "/projects/1/issues/1/clarifying_questions/chat", project_issue_clarifying_questions_path: "/projects/1/issues/1/clarifying_questions", request_changes_project_change_intent_path: "/projects/1/change_intents/1/request_changes", approve_project_change_intent_path: "/projects/1/change_intents/1/approve", discard_project_change_intent_path: "/projects/1/change_intents/1/discard", cancel_feature_intent_path: "/feature_intents/1/cancel", approve_feature_intent_path: "/feature_intents/1/approve", approve_plan_review_path: "/plan_reviews/1/approve", reject_plan_review_path: "/plan_reviews/1/reject", revise_plan_review_path: "/plan_reviews/1/revise", link_prerequisite_project_agent_runs_path: "/projects/1/agent_runs/link_prerequisite", resolve_closeout_project_agent_runs_path: "/projects/1/agent_runs/resolve_closeout", request_continuation_project_agent_runs_path: "/projects/1/agent_runs/request_continuation", resume_manual_review_project_agent_runs_path: "/projects/1/agent_runs/resume_manual_review", unblock_escalation_project_agent_runs_path: "/projects/1/agent_runs/unblock_escalation", clear_retry_abandonment_project_agent_runs_path: "/projects/1/agent_runs/clear_retry_abandonment", bootstrap_readiness_project_agent_runs_path: "/projects/1/agent_runs/bootstrap_readiness", partial_closeout_guide_path: "/inbox/partial-closeout-guide", edit_project_path: "/projects/1/edit", inbox_safe_return_target: "/inbox", inbox_entry_path: "/inbox/entry", inbox_layered_verification_finding_decision_path: "/inbox/layered-verification-findings/1/decision")
    # Pundit policy double — `policy(record).<predicate>?` returns true for
    # every predicate the navigation-relevant partials consult.
    policy_double = Struct.new(:run_agent?, :update?, :approve?, :toggle_pause?).new(true, true, true, true)
    view.define_singleton_method(:policy) { |_| policy_double }

    # Stash the github context-markdown accessor so a partial calling
    # `entry.context_markdown` doesn't reach the network.
    stub_github_client!
  end

  def notification_stub(description:, subject: nil, agent_run_recovery: false)
    INBOX_DETAIL_NOTIFICATION_STUB.new(description: description, subject: subject, agent_run_recovery: agent_run_recovery)
  end

  def stub_github_client!
    github_client = instance_double(GithubClient, issue_comments: [], add_labels_to_issue: true)
    allow(GithubClient).to receive(:new).and_return(github_client)
  end

  def render_detail_partial(entry)
    scoped_project = project
    selected_kind = entry.kind
    render partial: "dashboard/inbox_detail", locals: {
      entry: entry,
      scoped_project: scoped_project,
      selected_kind: selected_kind
    }
    Nokogiri::HTML.fragment(rendered)
  end

  # Mirror of the Stimulus controller's label derivation (`labelFor`) so the
  # guard asserts the same control text an operator sees projected in the bar.
  def projected_label(control)
    control.text.strip.presence || control["value"].to_s.strip
  end

  # Every lane designates the one control that performs its decision brief's
  # primary action via `data-inbox-primary-action`; the action bar projects it
  # with filled styling (@spec OPERATOR-INBOX-027).
  def assert_single_primary_action!(fragment, label)
    primaries = fragment.css("[data-inbox-primary-action]")
    expect(primaries.map { |control| projected_label(control) }).to eq([ label ])
  end

  # The guard. Walks every <a> and <form> in the detail pane and asserts that
  # each one satisfies exactly one of the three rules.
  def assert_navigation_intent!(fragment, kind:)
    rules_violated = []
    fragment.css("a").each do |anchor|
      href = anchor["href"].to_s
      next if href.empty?
      next if href.start_with?("#") # in-page anchor (no navigation intent)

      has_top_frame = anchor["data-turbo-frame"] == "_top"
      target_blank = anchor["target"] == "_blank"
      rel_noopener = anchor["rel"].to_s.split(/\s+/).include?("noopener")
      rel_noreferrer = anchor["rel"].to_s.split(/\s+/).include?("noreferrer")
      # Rule 2 is an *external* link rule: `target="_blank"` on an in-app path
      # is still an in-app navigation (Turbo or not), and silently opening it
      # in a new tab is exactly the drift the policy forbids. So the href must
      # itself resolve to an absolute `http(s)` destination.
      external_href = href.match?(%r{\Ahttps?://})
      whitelisted = INBOX_DETAIL_WHITELISTED_EMBEDDED_FLOWS.include?(anchor["data-turbo-frame-spec-whitelist"].to_s)

      next if has_top_frame || whitelisted || (external_href && target_blank && rel_noopener && rel_noreferrer)

      rules_violated << { kind: kind, kind_hint: "anchor", href: href, html: anchor.to_html.lines.first.to_s.strip }
    end

    fragment.css("form").each do |form|
      has_top_frame = form["data-turbo-frame"] == "_top"
      whitelisted = INBOX_DETAIL_WHITELISTED_EMBEDDED_FLOWS.include?(form["data-turbo-frame-spec-whitelist"].to_s)

      next if has_top_frame || whitelisted

      rules_violated << { kind: kind, kind_hint: "form", href: form["action"].to_s, html: form.to_html.lines.first.to_s.strip }
    end

    return if rules_violated.empty?

    summary = rules_violated.map do |v|
      "  - inbox kind `#{v[:kind]}` rendered a #{v[:kind_hint]} (href=`#{v[:href]}`) with no explicit Turbo navigation intent.\n" \
        "    snippet: #{v[:html]}"
    end.join("\n")
    raise InboxNavigationIntentViolation, <<~MSG
      #{rules_violated.size} inbox detail actions in kind `#{kind}` violate the navigation policy:

      #{summary}

      Every <a> and <form> in the inbox-detail Turbo Frame must satisfy exactly one of:

      1. `data-turbo-frame="_top"` on the element itself (or on the <form> for `button_to`/`form_with`).
      2. An external link whose href is an absolute `http(s)` URL, with `target="_blank"`
         (and a `rel="noopener noreferrer"`). An in-app href does NOT qualify, however the
         `target` is set — that would move internal navigation into a new tab.
      3. A whitelisted embedded flow: add `data-turbo-frame-spec-whitelist="<name>"` (with
         `<name>` listed in `INBOX_DETAIL_WHITELISTED_EMBEDDED_FLOWS`) and a code comment in
         the partial explaining why it intentionally renders inside the frame.
    MSG
  end

  # Per-kind contexts, each registering its kind in
  # `INBOX_DETAIL_GUARDED_KINDS` so the "coverage canary" at the bottom can hold
  # them to `Inbox::Queue::KINDS`. Adding an inbox kind means adding a context
  # here that builds the minimum Entry shape its partial needs to render
  # through its branches — the canary fails CI until that context exists.
  describe "clarifying_questions" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::CLARIFYING_QUESTIONS_KIND

    let(:entry) do
      build_entry.call(Inbox::Queue::CLARIFYING_QUESTIONS_KIND,
        record: entry_issue,
        questions: [ "What is X?" ])
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "clarifying_questions")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the answer submit as the single primary item action" do
      fragment = render_detail_partial(entry)
      assert_single_primary_action!(fragment, "Submit Answers")
    end
  end

  describe "plan_review" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::PLAN_REVIEW_KIND

    let(:plan_review_record) do
      TenantContext.with_system_access do
        create(:decomposition_decision,
          project: project,
          issue: entry_issue,
          workflow_id: "planning-workflow-1",
          decision_key: "planning-workflow-1:plan_review:pending",
          decision_type: "planning_outcome",
          outcome: DecompositionDecision::PLAN_PENDING_REVIEW_OUTCOME,
          plan_data: { "tasks" => [ { "title" => "Ship it", "description" => "Land the change end-to-end." } ] })
      end
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::PLAN_REVIEW_KIND,
        record: plan_review_record, issue: entry_issue,
        tasks: [ { "title" => "Ship it", "description" => "Land the change end-to-end." } ])
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "plan_review")
    end
  end

  describe "merge_approval" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::MERGE_APPROVAL_KIND

    let(:entry) do
      build_entry.call(Inbox::Queue::MERGE_APPROVAL_KIND,
        guidance: { heading: "Awaiting approval", instruction: "Approve the PR.",
                    approval_evidence: { "stale_approvals" => [] }, blockers: [], stale_approval: false })
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "merge_approval")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (stale approval)" do
      entry_with_stale_approval = build_entry.call(Inbox::Queue::MERGE_APPROVAL_KIND,
        guidance: {
          heading: "Approval needs review", instruction: "Review the current revision.",
          approval_evidence: {
            "stale_approvals" => [ {
              "approver_login" => "octocat", "approved_revision" => "abc123",
              "approved_at" => 1.hour.ago.iso8601, "current_revision" => "def456",
              "assessed_at" => Time.current.iso8601,
              "comparison_url" => "https://github.com/acme/alpha/compare/abc123...def456"
            } ]
          },
          blockers: [], stale_approval: true
        })
      fragment = render_detail_partial(entry_with_stale_approval)
      assert_navigation_intent!(fragment, kind: "merge_approval")
    end
  end

  describe "action_required" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::ACTION_REQUIRED_KIND

    # A real AgentRun row so `notification.subject.is_a?(AgentRun)` is truthy
    # and exercises the "View Agent Run" link branches. `instance_double`
    # cannot stand in here because verifying doubles still report false for
    # unrelated `is_a?` checks.
    let(:agent_run_subject) do
      TenantContext.with_system_access do
        create(:agent_run, project: project, issue: entry_issue)
      end
    end

    let(:entry) do
      # The simplest Notification record shape that satisfies the partial's
      # `entry.issue` and `notification.description` reads. The subject stays
      # nil so the most common (issue) branches render and the AgentRun branches
      # fall through (those get dedicated coverage below).
      build_entry.call(Inbox::Queue::ACTION_REQUIRED_KIND,
        record: notification_stub(description: "Resume the project.", subject: nil),
        summary_text: "Resume the project.",
        tasks: [ "Open the dashboard" ])
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (issue subject)" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "action_required")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the linked remediation action as the single primary item action" do
      entry_with_action_url = build_entry.call(Inbox::Queue::ACTION_REQUIRED_KIND,
        record: notification_stub(description: "Configure the project.", subject: nil),
        action_url: "/projects/1/edit",
        summary_text: "Configure the project.")
      allow(view).to receive(:inbox_entry_path).and_return("/inbox/entry-elsewhere")

      fragment = render_detail_partial(entry_with_action_url)

      assert_single_primary_action!(fragment, "Open linked action")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the fallback issue review link as the single primary item action" do
      fragment = render_detail_partial(entry)
      assert_single_primary_action!(fragment, "View Issue")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (action_url present, internal)" do
      entry_with_action_url = build_entry.call(Inbox::Queue::ACTION_REQUIRED_KIND,
        record: notification_stub(description: "Configure the project.", subject: nil),
        action_url: "/projects/1/edit",
        summary_text: "Configure the project.")
      allow(view).to receive(:inbox_entry_path).and_return("/inbox/entry-elsewhere")
      fragment = render_detail_partial(entry_with_action_url)
      assert_navigation_intent!(fragment, kind: "action_required")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (action_url present, external)" do
      entry_with_action_url = build_entry.call(Inbox::Queue::ACTION_REQUIRED_KIND,
        record: notification_stub(description: "Re-grant the GitHub permission.", subject: nil),
        action_url: "https://example.com/runners/1/edit",
        summary_text: "Re-grant the GitHub permission.")
      allow(view).to receive(:inbox_entry_path).and_return("/inbox/entry-elsewhere")
      fragment = render_detail_partial(entry_with_action_url)
      assert_navigation_intent!(fragment, kind: "action_required")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (agent-run subject)" do
      entry_with_agent_run_subject = build_entry.call(Inbox::Queue::ACTION_REQUIRED_KIND,
        issue: nil,
        record: notification_stub(description: "Resume the project.", subject: agent_run_subject),
        title_text: "Resume the project.")
      fragment = render_detail_partial(entry_with_agent_run_subject)
      assert_navigation_intent!(fragment, kind: "action_required")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (action_url present, agent-run subject)" do
      entry_with_action_url_and_agent_run = build_entry.call(Inbox::Queue::ACTION_REQUIRED_KIND,
        issue: nil,
        record: notification_stub(description: "Resume the project.", subject: agent_run_subject),
        action_url: "/projects/#{project.id}/agent_runs",
        title_text: "Resume the project.")
      allow(view).to receive(:inbox_entry_path).and_return("/inbox/entry-elsewhere")
      fragment = render_detail_partial(entry_with_action_url_and_agent_run)
      assert_navigation_intent!(fragment, kind: "action_required")
    end

    # @spec AGENT-RETRY-020
    it "labels the run recovery link and offers an unpause action for a paused issue" do
      entry_issue.update!(paused: true)
      recovery_entry = build_entry.call(Inbox::Queue::ACTION_REQUIRED_KIND,
        record: notification_stub(description: "Resume the run.", subject: agent_run_subject, agent_run_recovery: true),
        action_url: "/projects/#{project.id}/agent_runs/#{agent_run_subject.id}",
        summary_text: "Resume the run.")
      allow(view).to receive(:inbox_entry_path).and_return("/inbox/entry-elsewhere")

      fragment = render_detail_partial(recovery_entry)

      assert_single_primary_action!(fragment, "Review run and recovery options")
      expect(fragment.css("form").map { |form| form["action"] })
        .to include(a_string_matching(%r{/issues/#{entry_issue.id}/toggle_pause}))
      assert_navigation_intent!(fragment, kind: "action_required")
    end
  end

  describe "escalated_pr" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::ESCALATED_PR_KIND

    let(:escalated_record) do
      # Real Issue row keeps `entry.issue.github_url` resolvable; the
      # `block.record` is the Inbox::EscalatedPullRequests::Entry struct shape
      # the partial consults (reason, counters, operator_paused,
      # last_progress_at).
      Struct.new(:reason, :pull_request, :operator_paused, :counters, :last_progress_at, keyword_init: true)
        .new(reason: Issue::PR_ESCALATION_REASON_AWAITING_APPROVAL, pull_request: entry_issue,
          operator_paused: false, counters: [], last_progress_at: 3.days.ago)
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::ESCALATED_PR_KIND,
        record: escalated_record,
        summary_text: "Awaiting owner approval")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (awaiting_approval)" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "escalated_pr")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (operational failures)" do
      entry_with_ops_failure = build_entry.call(Inbox::Queue::ESCALATED_PR_KIND,
        record: Struct.new(:reason, :pull_request, :operator_paused, :counters, :last_progress_at, keyword_init: true)
          .new(reason: Issue::PR_ESCALATION_REASON_OPERATIONAL_FAILURES, pull_request: entry_issue,
            operator_paused: false, counters: [], last_progress_at: 1.hour.ago),
        summary_text: "Operational failures")
      fragment = render_detail_partial(entry_with_ops_failure)
      assert_navigation_intent!(fragment, kind: "escalated_pr")
    end
  end

  describe "manual_review" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::MANUAL_REVIEW_KIND

    let(:manual_review_issue) do
      TenantContext.with_system_access do
        issue = create(:issue, project: project, github_number: 11)
        issue.update!(paid_state: "manual_review", manual_review_reason: "Budget cap reached.")
        issue
      end
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::MANUAL_REVIEW_KIND,
        record: manual_review_issue, issue: manual_review_issue,
        summary_text: "Budget cap reached.",
        questions: [ "Override the budget?" ])
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "manual_review")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the recorded-issue review link as the single primary item action for an unclassified hold" do
      fragment = render_detail_partial(entry)
      assert_single_primary_action!(fragment, "View Issue")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the preserved-question answer submit as the single primary item action for an enhancement hold" do
      enhancement_issue = TenantContext.with_system_access do
        issue = create(:issue, project: project, github_number: 21)
        issue.update!(paid_state: "manual_review", manual_review_reason: "Round limit reached.")
        issue
      end
      enhancement_entry = build_entry.call(Inbox::Queue::MANUAL_REVIEW_KIND,
        record: enhancement_issue, issue: enhancement_issue,
        summary_text: "Round limit reached.",
        questions: [ "Override the budget?" ])

      fragment = render_detail_partial(enhancement_entry)

      assert_single_primary_action!(fragment, "Submit Answers")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the intent-validation submit as the single primary item action for a reopened issue" do
      reopened_issue = TenantContext.with_system_access do
        issue = create(:issue, project: project, github_number: 22)
        issue.update!(paid_state: "manual_review", manual_review_reason: Issue::REOPEN_REVIEW_REQUIRED_REASON)
        issue
      end
      reopened_entry = build_entry.call(Inbox::Queue::MANUAL_REVIEW_KIND,
        record: reopened_issue, issue: reopened_issue,
        summary_text: "Reopened after closure.")

      fragment = render_detail_partial(reopened_entry)

      assert_single_primary_action!(fragment, "Record intent validation")
    end
  end

  describe "intent_conformance" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::INTENT_CONFORMANCE_KIND

    let(:intent_verdict) do
      TenantContext.with_system_access do
        IntentConformanceVerdict.create!(
          project: project,
          issue: entry_issue,
          pr_head_sha: "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef",
          approved_design_revision: "cafef00dcafef00dcafef00dcafef00dcafef00d",
          outcome: "material_drift",
          cited_claims: [ { "design_ref" => "RDR-067", "claim_text" => "Approved scope." } ],
          cited_diff_locations: [ { "file" => "app/foo.rb", "anchor" => "5" } ],
          reasoning_summary: "Off-scope change.",
          evaluated_at: 1.hour.ago,
          reviewer_model: "test-model"
        )
      end
    end
    let(:intent_record) do
      Struct.new(:summary, :verdict, :latest_decision, keyword_init: true)
        .new(summary: "Off-scope change.", verdict: intent_verdict, latest_decision: nil)
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::INTENT_CONFORMANCE_KIND,
        record: intent_record, issue: entry_issue)
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "intent_conformance")
    end
  end

  describe "feature_decision" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::FEATURE_DECISION_KIND

    let(:feature_intent_record) do
      TenantContext.with_system_access do
        create(:feature_intent, :ready_for_approval, project: project, title: "Approve the feature.",
          brief: "Ship the feature.").tap do |feature_intent|
          create(:feature_intent_design_pr, feature_intent: feature_intent, pull_request_number: 41)
          create(:feature_intent_issue, feature_intent: feature_intent, issue: entry_issue)
        end
      end
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::FEATURE_DECISION_KIND,
        record: feature_intent_record, issue: nil, summary_text: "Ready for approval.",
        title_text: feature_intent_record.title)
    end

    before do
      # `Inbox::FeatureDecisionSummary.call(feature_intent: ...)` reaches into
      # `feature_intent.approved_by` for the approved_waiting_for_merge label;
      # stub it so the trace is happy when the record happens to match that
      # branch too.
      allow(Inbox::FeatureDecisionSummary).to receive(:call).and_return("Ready for approval.")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "feature_decision")
    end
  end

  describe "retry_limited" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::RETRY_LIMITED_KIND

    let(:retry_issue) do
      TenantContext.with_system_access do
        issue = create(:issue, project: project, github_number: 8)
        issue.update_columns(runner_retry_abandoned_at: 1.hour.ago,
          runner_retry_abandon_reason: "Retry cap reached")
        issue
      end
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::RETRY_LIMITED_KIND,
        issue: retry_issue,
        summary_text: "Retry cap reached.")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "retry_limited")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the project runs recovery link as an item action" do
      fragment = render_detail_partial(entry)
      link = fragment.css("a[data-inbox-action]").find { |candidate| candidate.text.strip == "Open project runs" }

      expect(link).to be_present
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (push blocked)" do
      push_blocked_issue = TenantContext.with_system_access do
        create(:issue, project: project, github_number: 9).tap do |issue|
          issue.update_columns(runner_retry_abandoned_at: 1.hour.ago,
            runner_retry_abandon_reason: "Push rejected: GitHub App lacks workflows permission")
        end
      end
      push_blocked_entry = build_entry.call(Inbox::Queue::RETRY_LIMITED_KIND,
        issue: push_blocked_issue,
        summary_text: "GitHub App cannot push workflow changes.")
      fragment = render_detail_partial(push_blocked_entry)
      assert_navigation_intent!(fragment, kind: "retry_limited")
    end
  end

  describe "change_intent_draft" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::CHANGE_INTENT_DRAFT_KIND

    let(:change_intent) do
      TenantContext.with_system_access do
        create(:change_intent, :draft, project: project, title: "Prefer sliding window")
      end
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::CHANGE_INTENT_DRAFT_KIND,
        record: change_intent,
        summary_text: change_intent.intent.to_s,
        title_text: change_intent.title)
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "change_intent_draft")
    end
  end

  describe "partial_closeout" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::PARTIAL_CLOSEOUT_KIND

    let(:stalled_status) do
      Struct.new(:reason, :outcome, :blockers, :unresolved_prerequisites, :evidence, :technical_evidence, :admissible,
        :open_request, :resolved_current_generation, :stalled?, keyword_init: true)
        .new(reason: "merged partial PR keeps auto-pick off",
          outcome: "Merged partial PR", blockers: [], unresolved_prerequisites: [],
          evidence: Struct.new(:merged_prs, :terminal_at, :no_code_required_at, keyword_init: true)
            .new(merged_prs: [], terminal_at: 1.day.ago, no_code_required_at: nil),
          technical_evidence: [],
          admissible: false, open_request: nil, resolved_current_generation: false, stalled?: true)
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::PARTIAL_CLOSEOUT_KIND,
        record: entry_issue, closeout_status: stalled_status, issue: entry_issue,
        summary_text: "Merged partial PR keeps this open issue out of automatic scheduling")
    end

    before do
      TenantContext.with_system_access do
        assessment_result = Struct.new(:stale?, :source_revision, :intent_revision,
          :assessment, :criteria, :next_action, :assessed_at, keyword_init: true)
          .new(stale?: false, source_revision: "abc", intent_revision: "def",
            assessment: { "classification" => "partial" }, criteria: [],
            next_action: { "explanation" => "Ask a human." }, assessed_at: nil)
        allow(PartialCloseouts::Assessment).to receive(:call).and_return(assessment_result)
      end
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "partial_closeout")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the prerequisite link submit as the single primary item action" do
      fragment = render_detail_partial(entry)
      assert_single_primary_action!(fragment, "Link prerequisite")
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "explains the recovered audit capacity without claiming a retry has started" do
      allow(PartialCloseouts::Assessment).to receive(:call).and_return(
        PartialCloseouts::Assessment::Result.new(stale: true, assessment: {}, criteria: [], next_action: {},
          source_revision: nil, current_source_revision: "abc", intent_revision: nil, assessed_at: nil)
      )
      allow(PartialCloseouts::AutoAudit).to receive(:retry_state).and_return(
        PartialCloseouts::AutoAudit::RetryState.new(code: :memory_capacity_recovered, attempts: 1, max_attempts: 3)
      )

      fragment = render_detail_partial(entry)

      expect(fragment.text).to include("more memory", "1 of 3 attempts", "admission")
      expect(fragment.text).not_to include("retries for this evidence generation stopped")
    end

    # @spec PARTIAL-CLOSEOUT-056
    it "renders the retry-exhaustion stop reason with its attempt count and operator action" do
      TenantContext.with_system_access do
        assessment_result = Struct.new(:stale?, :source_revision, :intent_revision,
          :assessment, :criteria, :next_action, :assessed_at, keyword_init: true)
          .new(stale?: true, source_revision: "abc", intent_revision: "def",
            assessment: { "classification" => "partial" }, criteria: [],
            next_action: { "explanation" => "Ask a human." }, assessed_at: nil)
        allow(PartialCloseouts::Assessment).to receive(:call).and_return(assessment_result)
        allow(PartialCloseouts::AutoAudit).to receive(:retry_state).and_return(
          PartialCloseouts::AutoAudit::RetryState.new(code: :retry_exhausted, attempts: 3, max_attempts: 3)
        )
      end

      fragment = render_detail_partial(entry)

      expect(fragment.text).to include("Automatic acceptance-audit retries for this evidence generation stopped after")
      expect(fragment.text).to include("3 of 3 attempts")
      expect(fragment.text).to include("(retry exhausted)")
      expect(fragment.text).to include("fresh audit")
    end

    # @spec PARTIAL-CLOSEOUT-056
    it "renders the budget-exhaustion stop reason with its attempt count and operator action" do
      TenantContext.with_system_access do
        assessment_result = Struct.new(:stale?, :source_revision, :intent_revision,
          :assessment, :criteria, :next_action, :assessed_at, keyword_init: true)
          .new(stale?: true, source_revision: "abc", intent_revision: "def",
            assessment: { "classification" => "partial" }, criteria: [],
            next_action: { "explanation" => "Ask a human." }, assessed_at: nil)
        allow(PartialCloseouts::Assessment).to receive(:call).and_return(assessment_result)
        allow(PartialCloseouts::AutoAudit).to receive(:retry_state).and_return(
          PartialCloseouts::AutoAudit::RetryState.new(code: :budget_exhausted, attempts: 1, max_attempts: 3)
        )
      end

      fragment = render_detail_partial(entry)

      expect(fragment.text).to include("Automatic acceptance-audit retries for this evidence generation stopped after")
      expect(fragment.text).to include("1 of 3 attempts")
      expect(fragment.text).to include("(budget exhausted)")
      expect(fragment.text).to include("fresh audit")
    end
  end

  describe "test_review_pending" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::TEST_REVIEW_PENDING_KIND

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      entry = build_entry.call(Inbox::Queue::TEST_REVIEW_PENDING_KIND)
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "test_review_pending")
    end
  end

  describe "project_setup_pending" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::PROJECT_SETUP_PENDING_KIND

    let(:project_for_setup) do
      TenantContext.with_system_access do
        create(:project, account: account, created_by: owner, owner: "acme", repo: "beta",
          auto_pick_enabled: true, active: true, tdd_mode: "strict",
          readiness_gaps: [ { "kind" => "missing_ci", "description" => "CI is required.", "evidence" => {} } ])
      end
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::PROJECT_SETUP_PENDING_KIND,
        project: project_for_setup, record: project_for_setup, issue: nil,
        action_url: "/projects/#{project_for_setup.id}/edit",
        summary_text: "1 setup prerequisite needs attention.",
        title_text: "Set up acme/beta",
        tasks: [ "CI is required." ])
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "project_setup_pending")
    end

    # @spec OPERATOR-INBOX-027
    it "designates the project settings recovery link as an item action" do
      fragment = render_detail_partial(entry)
      link = fragment.css("a[data-inbox-action]").find { |candidate| candidate.text.strip == "Open project settings" }

      expect(link).to be_present
    end
  end

  describe "traceability_gap" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::TRACEABILITY_GAP_KIND

    let(:finding) do
      TenantContext.with_system_access do
        DesignArtifactFinding.create!(
          project: project,
          account: account,
          fingerprint: Digest::SHA256.hexdigest("gap-fingerprint"),
          artifact_path: "docs/rdrs/RDR-063-example.md",
          revision: "abcdef0123",
          state: "missing_tree",
          evidence: [ "No links were found." ],
          covered_at: Time.current,
          status: "open"
        )
      end
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::TRACEABILITY_GAP_KIND,
        record: finding, issue: nil, tasks: [ "No links were found." ],
        summary_text: "Missing tree", title_text: "Traceability gap: docs/rdrs/RDR-063-example.md")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "traceability_gap")
    end

    # @spec OPERATOR-INBOX-027
    it "places every traceability action, including the disclosed filing action, in the action source" do
      source = render_detail_partial(entry).at_css("[data-inbox-actions-target='source']")
      labels = source.css("button, input[type='submit']").map { |control| control.text.strip.presence || control["value"] }

      expect(labels).to include(
        "Link existing work",
        "Defer",
        "Dismiss / not applicable",
        "File issue and link finding",
        "Recheck",
        "Chat about this (optional)"
      )
    end
  end

  # @spec LAYERED-VERIFY-015 LAYERED-VERIFY-016
  describe "layered_verification_finding" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::LAYERED_VERIFICATION_FINDING_KIND

    let(:finding) do
      TenantContext.with_system_access do
        create(:layered_verification_finding, project: project).tap do |record|
          record.agent_run.update!(external_metadata: { "layered_verification" => { "target_revision" => "abc123" } })
        end
      end
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::LAYERED_VERIFICATION_FINDING_KIND,
        record: finding, issue: nil, title_text: "Verification finding")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "layered_verification_finding")
    end
  end

  # @spec AUTO-PICK-QUEUE-015 AUTO-PICK-QUEUE-020 AUTO-PICK-QUEUE-023 AUTO-PICK-QUEUE-024
  describe "dependency_cycle" do
    INBOX_DETAIL_GUARDED_KINDS << Inbox::Queue::DEPENDENCY_CYCLE_KIND

    let(:cycle_edge) do
      Struct.new(:id, :from_id, :to_id, :declaration_source, :declaration_url)
        .new(1, entry_issue.id, entry_issue.id, "issue_comment", "https://github.com/acme/widgets/issues/42#issuecomment-1")
    end
    let(:cycle) do
      Struct.new(:issues, :effective_edges, :downstream_issues, :project, :fingerprint, :occurrence) do
        def umbrella_for(_issue) = nil
      end.new([ entry_issue ], [ cycle_edge ], [], entry_issue.project, "test-fingerprint", "state:dependency_cycle:test")
    end
    let(:entry) do
      build_entry.call(Inbox::Queue::DEPENDENCY_CYCLE_KIND,
        record: cycle, issue: nil, title_text: "Dependency cycle", summary_text: "0 downstream issues remain held.")
    end

    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "dependency_cycle")
    end

    # A completed analysis run surfaces the "Check analysis status" link
    # (`_inbox_detail_dependency_cycle.html.erb`); the example above never
    # exercises that branch because no AgentRun matches the cycle's
    # fingerprint. Regression coverage for #4823: that link must carry
    # `data-turbo-frame="_top"` or clicking it inside the `inbox-detail`
    # frame produces Turbo "Content missing".
    it "every <a> and <form> in the detail pane declares explicit Turbo navigation intent (analysis run completed)" do
      TenantContext.with_system_access do
        create(:agent_run, :completed, project: entry_issue.project, goal: AgentRun::CYCLE_ANALYSIS_GOAL,
          external_metadata: { CycleAnalyses::METADATA_KEY => { "fingerprint" => cycle.fingerprint, "occurrence" => cycle.occurrence } },
          verification_result: { CycleAnalyses::RESULT_KEY => { "recommendation" => { "summary" => "Review the edge." }, "coverage" => {} } })
      end
      fragment = render_detail_partial(entry)
      assert_navigation_intent!(fragment, kind: "dependency_cycle")

      view_run_link = fragment.css("a").find { |anchor| anchor.text.strip == "Check analysis status" }
      expect(view_run_link).to be_present
      expect(view_run_link["data-turbo-frame"]).to eq("_top")
    end
  end

  # @spec INBOX-NAV-INTENT-002
  # The negative test: render an inbox detail partial with an additional
  # nonconforming element and run the guard against the augmented fragment —
  # proves the guard's assertion bites so a future regression cannot silently
  # disable it. The harness injects a deliberately nonconforming anchor so
  # the assertion has a known violation to detect.
  describe "guard bites on a nonconforming action (negative test)" do
    let(:entry) { build_entry.call(Inbox::Queue::CLARIFYING_QUESTIONS_KIND, record: entry_issue, questions: [ "What is X?" ]) }

    it "raises InboxNavigationIntentViolation when an internal <a> in the detail pane has no explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      augmented_fragment = Nokogiri::HTML.fragment(fragment.to_html + '<a href="/inbox/never-set">Missing intent</a>')

      expect {
        assert_navigation_intent!(augmented_fragment, kind: "clarifying_questions")
      }.to raise_error(InboxNavigationIntentViolation, %r{/inbox/never-set})
    end

    it "raises InboxNavigationIntentViolation when an internal <form> in the detail pane has no explicit Turbo navigation intent" do
      fragment = render_detail_partial(entry)
      augmented_fragment = Nokogiri::HTML.fragment(fragment.to_html + '<form action="/forbidden"><button>Go</button></form>')

      expect {
        assert_navigation_intent!(augmented_fragment, kind: "clarifying_questions")
      }.to raise_error(InboxNavigationIntentViolation, %r{/forbidden})
    end

    it "does NOT raise when a newly added action declares `data-turbo-frame=_top`" do
      fragment = render_detail_partial(entry)
      augmented_fragment = Nokogiri::HTML.fragment(
        fragment.to_html + '<a href="/inbox/allowed" data-turbo-frame="_top">Allowed</a>'
      )

      expect {
        assert_navigation_intent!(augmented_fragment, kind: "clarifying_questions")
      }.not_to raise_error
    end

    it "raises when a form carries `data-turbo-frame-spec-whitelist` with a name not in the allowlist" do
      fragment = render_detail_partial(entry)
      augmented_fragment = Nokogiri::HTML.fragment(
        fragment.to_html + '<form action="/sneaky" data-turbo-frame-spec-whitelist="sneaky-name">Go</form>'
      )

      expect {
        assert_navigation_intent!(augmented_fragment, kind: "clarifying_questions")
      }.to raise_error(InboxNavigationIntentViolation, %r{/sneaky})
    end

    it "raises when an anchor carries `data-turbo-frame-spec-whitelist` with a name not in the allowlist" do
      fragment = render_detail_partial(entry)
      augmented_fragment = Nokogiri::HTML.fragment(
        fragment.to_html + '<a href="/sneaky" data-turbo-frame-spec-whitelist="sneaky-name">Go</a>'
      )

      expect {
        assert_navigation_intent!(augmented_fragment, kind: "clarifying_questions")
      }.to raise_error(InboxNavigationIntentViolation, %r{/sneaky})
    end

    it "raises when an external-looking anchor carries `rel=\"noopener\"` without `noreferrer`" do
      fragment = render_detail_partial(entry)
      augmented_fragment = Nokogiri::HTML.fragment(
        fragment.to_html + '<a href="https://example.com/partial-noopener" target="_blank" rel="noopener">Go</a>'
      )

      expect {
        assert_navigation_intent!(augmented_fragment, kind: "clarifying_questions")
      }.to raise_error(InboxNavigationIntentViolation, %r{/partial-noopener})
    end

    it "raises when an internal anchor carries the full external-link attribute set" do
      fragment = render_detail_partial(entry)
      augmented_fragment = Nokogiri::HTML.fragment(
        fragment.to_html + '<a href="/projects/1" target="_blank" rel="noopener noreferrer">Go</a>'
      )

      expect {
        assert_navigation_intent!(augmented_fragment, kind: "clarifying_questions")
      }.to raise_error(InboxNavigationIntentViolation, %r{/projects/1})
    end

    it "does NOT raise when a new action is an absolute external link opened in a new tab" do
      fragment = render_detail_partial(entry)
      augmented_fragment = Nokogiri::HTML.fragment(
        fragment.to_html + '<a href="https://example.com/external" target="_blank" rel="noopener noreferrer">Go</a>'
      )

      expect {
        assert_navigation_intent!(augmented_fragment, kind: "clarifying_questions")
      }.not_to raise_error
    end
  end

  # @spec INBOX-NAV-INTENT-003
  # The inheritance canary. "New inbox kinds inherit the guard automatically"
  # is only true while coverage and `Inbox::Queue::KINDS` move together, so
  # these examples fail CI on drift instead of leaving the guard quietly
  # covering less than the inbox dispatches.
  describe "coverage canary" do
    it "walks every inbox kind Inbox::Queue dispatches" do
      covered = INBOX_DETAIL_GUARDED_KINDS.uniq

      expect(covered).to match_array(Inbox::Queue::KINDS), <<~MSG
        Inbox kinds and this spec's per-kind contexts have drifted apart.
          Kinds with no context here: #{(Inbox::Queue::KINDS - covered).inspect}
          Contexts for kinds Inbox::Queue no longer defines: #{(covered - Inbox::Queue::KINDS).inspect}
        Add a `describe "<kind>"` context that registers its kind in
        `INBOX_DETAIL_GUARDED_KINDS`, and drop the stale ones (#4502).
      MSG
    end

    it "dispatches every inbox kind explicitly in `_inbox_detail.html.erb`" do
      dispatcher = Rails.root.join("app/views/dashboard/_inbox_detail.html.erb").read
      dispatched_kinds = dispatcher.scan(%r{"dashboard/inbox_detail_([a-z_]+)"}).flatten.uniq
      undispatched = Inbox::Queue::KINDS - dispatched_kinds

      expect(undispatched).to be_empty, <<~MSG
        These inbox kinds have no matching detail partial dispatched by
        `app/views/dashboard/_inbox_detail.html.erb`: #{undispatched.inspect}
        They would silently render the `plan_review` partial through the `else` fallback,
        so the guard would never walk their own actions (#4502).
      MSG
    end

    it "lists every `*_KIND` constant Inbox::Queue defines as a dispatched kind" do
      declared_kinds = Inbox::Queue.constants(false).grep(/_KIND\z/).map { |name| Inbox::Queue.const_get(name, false) }

      expect(declared_kinds).to match_array(Inbox::Queue::KINDS), <<~MSG
        `Inbox::Queue` declares kind constants outside `KINDS`: #{(declared_kinds - Inbox::Queue::KINDS).inspect}.
        A kind missing from `KINDS` never reaches the inbox, so this spec cannot guard it (#4502).
      MSG
    end
  end
end
