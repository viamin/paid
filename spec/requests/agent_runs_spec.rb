# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe "AgentRuns" do
  # @spec TEST-SUITE-017
  include_context "with stable agent run request project"

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PAID_DOCKER_BACKING_STORE_PROBE_PATH").and_return(nil)
  end

  describe "POST /projects/:project_id/agent_runs/validate_local_snapshot" do
    let(:github_client) { instance_double(GithubClient) }

    before do
      sign_in user
      allow(GithubClient).to receive(:new).and_return(github_client)
      allow(github_client).to receive(:commit).and_return(OpenStruct.new(sha: "a" * 40))
    end

    # @spec PARTIAL-CLOSEOUT-072
    it "queues an authorized local snapshot validation" do
      issue = create(:issue, project: project)
      requirement = create(:pre_commit_requirement, project: project, account: account, run_before_commit: false)
      patch = "diff --git a/lib/example.rb b/lib/example.rb\n--- a/lib/example.rb\n+++ b/lib/example.rb\n@@ -1 +1 @@\n-old\n+new\n"

      expect {
        post validate_local_snapshot_project_agent_runs_path(project), params: {
          issue_id: issue.id,
          requirement_id: requirement.id,
          parent_revision: "a" * 40,
          patch: patch,
          patch_sha256: Digest::SHA256.hexdigest(patch),
          criterion: "Private repair QA"
        }
      }.to change(AgentRun, :count).by(1)

      run = AgentRun.last
      expect(run).to have_attributes(project: project, issue: issue, status: "queued",
        goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, synthetic: true)
      expect(response).to redirect_to(project_agent_run_path(project, run))
    end

    # @spec PARTIAL-CLOSEOUT-072
    it "rejects a parent revision that does not resolve in the project's repository" do
      issue = create(:issue, project: project)
      requirement = create(:pre_commit_requirement, project: project, account: account, run_before_commit: false)
      patch = "diff --git a/lib/example.rb b/lib/example.rb\n--- a/lib/example.rb\n+++ b/lib/example.rb\n@@ -1 +1 @@\n-old\n+new\n"
      allow(github_client).to receive(:commit).and_raise(GithubClient::NotFoundError)

      expect {
        post validate_local_snapshot_project_agent_runs_path(project), params: {
          issue_id: issue.id,
          requirement_id: requirement.id,
          parent_revision: "b" * 40,
          patch: patch,
          patch_sha256: Digest::SHA256.hexdigest(patch),
          criterion: "Private repair QA"
        }
      }.not_to change(AgentRun, :count)

      expect(response).to redirect_to(dashboard_path)
      expect(flash[:alert]).to eq("The parent revision is not available in this project's repository.")
    end

    # @spec PARTIAL-CLOSEOUT-072
    it "rejects an issue outside the requested project" do
      other_project = create(:project, account: account, created_by: user)
      issue = create(:issue, project: other_project)
      requirement = create(:pre_commit_requirement, project: project, account: account, run_before_commit: false)

      expect {
        post validate_local_snapshot_project_agent_runs_path(project), params: {
          issue_id: issue.id, requirement_id: requirement.id
        }
      }.not_to change(AgentRun, :count)

      expect(response).to redirect_to(dashboard_path)
      expect(flash[:alert]).to eq("Select an issue and enabled validation recipe.")
    end
  end

  describe "GET /agent_runs" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        get agent_runs_path
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "renders the index page" do
        get agent_runs_path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Agent Runs")
      end

      # @spec FOCUSED-RUN-017 AGENT-RUNS-INDEX-003
      it "shows review reconciliation for no-output runs without loading their full metadata" do
        run = create(:agent_run, project: project, status: "no_output", error_message: "no_changes",
          goal: "create_pr", source_pull_request_number: 42,
          external_metadata: {
            "unrelated_payload" => "large diagnostic data",
            "review_thread_assessment" => {
              "status" => "authorized", "head_sha" => "head", "resolution" => {
                "head_sha" => "head", "resolved_thread_ids" => [ "thread_1" ], "failed_count" => 0
              }
            }
          })

        listed_run = AgentRun.excluding_list_payload.find(run.id)
        expect(listed_run).not_to have_attribute(:external_metadata)

        get agent_runs_path

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("No Output", "1 review thread resolved")
        expect(response.body).not_to include("large diagnostic data")
      end

      # @spec AGENT-RUNS-INDEX-003
      it "does not load large execution payloads for listed runs" do
        create(:agent_run, project: project, streaming_turns_data: [ { "turn" => 1 } ])

        queries = capture_queries { get agent_runs_path }
        run_page_query = queries.find { |sql| sql.match?(/FROM "agent_runs".*ORDER BY.*LIMIT/m) }

        expect(response).to have_http_status(:ok)
        expect(run_page_query).to be_present
        expect(run_page_query).to include('"agent_runs"."id"')
        expect(run_page_query).not_to include('"agent_runs"."streaming_turns_data"')
      end

      it "shows agent runs across all projects" do
        create(:agent_run, project: project, agent_type: "claude_code", status: "completed")
        get agent_runs_path
        expect(response.body).to include(project.name)
      end

      # @spec LIVE-PREVIEW-003
      it "excludes synthetic operational runs from the account-wide index" do
        real = create(:agent_run, :running, project: project)
        create(:agent_run, :running, :synthetic, project: project)

        get agent_runs_path

        expect(response.body).to include(project_agent_run_path(project, real))
        expect(response.body).not_to include(project_agent_run_path(project, AgentRun.where(synthetic: true).last))
      end

      it "shows each run goal type label without redundant tooltips" do
        run = create(:agent_run, :with_custom_prompt, project: project, goal: "create_pr",
          custom_prompt: "Implement multi-step OAuth token refresh handling for stale sessions")

        get agent_runs_path

        document = parsed_html

        expect(goal_column_index(document)).not_to be_nil

        goal_cell = goal_cell_for_run(document, run)
        truncated_label = goal_cell.at_css("span.block.truncate")

        expect(goal_cell.text).to include("PR Creation")
        expect(truncated_label["title"]).to be_nil
        expect(goal_cell.at_css('details')).to be_nil
        expect(goal_cell.at_css('span[role="tooltip"]')).to be_nil
      end

      it "aligns the Runner header with runner values in each row" do
        owner = project.effective_owner
        configured_runner = owner.runners.create!(
          runner_key: "cursor",
          auth_type: "subscription",
          name: "Cursor Stable",
          enabled_for_agent_runs: true
        )
        run = create(:agent_run, :with_custom_prompt, project: project, runner: configured_runner,
          final_runner: configured_runner.routing_key)

        get agent_runs_path

        runner_cell = cell_for_run(parsed_html, run, "Runner")

        expect(runner_cell.text.squish).to eq(configured_runner.display_name)
      end

      it "renders exactly one Runner column" do
        run = create(:agent_run, :with_custom_prompt, project: project, goal: "create_pr")

        get agent_runs_path

        document = parsed_html
        runner_headers = document.css("thead th").select { |header| header.text.squish == "Runner" }
        runner_cells = document.css("tbody tr##{ActionView::RecordIdentifier.dom_id(run)} td")
          .select { |cell| cell.text.squish == Runner.display_name_for(run.effective_runner) }

        expect(runner_headers.size).to eq(1)
        expect(runner_cells.size).to eq(1)
      end

      it "shows a deleted-runner fallback label in the Runner column" do
        run = create(:agent_run, :with_custom_prompt, project: project, runner: nil,
          final_runner: "runner:999999")

        get agent_runs_path

        runner_cell = cell_for_run(parsed_html, run, "Runner")

        expect(runner_cell.text.squish).to eq(ApplicationHelper::MISSING_RUNNER_ENTRY_LABEL)
      end

      it "shows the deleted-runner fallback label when the final routed runner is missing" do
        initial_runner = project.effective_owner.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        run = create(:agent_run, :with_custom_prompt, project: project, runner: initial_runner,
          final_runner: "runner:999999")

        get agent_runs_path

        runner_cell = cell_for_run(parsed_html, run, "Runner")

        expect(runner_cell.text.squish).to eq(ApplicationHelper::MISSING_RUNNER_ENTRY_LABEL)
      end

      it "does not show another owner's routed runner label in the Runner column" do
        other_user = create(:user)
        other_runner = create(:runner, user: other_user, runner_key: "cursor", name: "Other Owner Cursor")
        run = create(:agent_run, :with_custom_prompt, project: project, runner: nil,
          final_runner: other_runner.routing_key)

        get agent_runs_path

        runner_cell = cell_for_run(parsed_html, run, "Runner")

        expect(runner_cell.text.squish).to eq(ApplicationHelper::MISSING_RUNNER_ENTRY_LABEL)
        expect(response.body).not_to include(other_runner.display_name)
      end

      it "normalizes legacy final_runner aliases in the Runner column" do
        run = create(:agent_run, :with_custom_prompt, project: project, runner: nil,
          final_runner: "claude_code", agent_type: "claude_code")

        get agent_runs_path

        runner_cell = cell_for_run(parsed_html, run, "Runner")

        expect(runner_cell.text.squish).to eq(Runner.display_name_for("claude"))
      end

      it "shows distinct goal and context values for create_pr runs" do
        issue = create(:issue, project: project, title: "Fix flaky webhook retry handling")
        run = create(:agent_run, :with_custom_prompt, project: project, issue: issue,
          custom_prompt: "Rendered task instructions that should not appear")

        get agent_runs_path

        document = parsed_html
        goal_cell = goal_cell_for_run(document, run)
        context_cell = cell_for_run(document, run, "Context")

        expect(goal_cell.text).to include("PR Creation")
        expect(goal_cell.text).not_to include(issue.title)
        expect(goal_cell.text).not_to include(run.custom_prompt)
        expect(context_cell.text).to include("Issue ##{issue.github_number}")
      end

      it "shows review goal labels separately from review context" do
        run = create(:agent_run, :review_goal, :with_custom_prompt, project: project, issue: nil,
          custom_prompt: "Generated review instructions that should not appear",
          source_pull_request_number: 87)

        get agent_runs_path

        document = parsed_html
        goal_cell = goal_cell_for_run(document, run)
        context_cell = cell_for_run(document, run, "Context")

        expect(goal_cell.text).to include("Code Review")
        expect(goal_cell.text).not_to include("PR #87")
        expect(goal_cell.text).not_to include(run.custom_prompt)
        expect(context_cell.text).to include("PR #87")
      end

      it "shows the source pull request title as a review context tooltip" do
        source_pull_request = create(:issue, :pull_request, project: project, github_number: 87,
          title: "Tighten dashboard review context tooltips")
        run = create(:agent_run, :review_goal, :with_custom_prompt, project: project, issue: nil,
          source_pull_request_number: source_pull_request.github_number)

        get agent_runs_path

        context_cell = cell_for_run(parsed_html, run, "Context")
        tooltip_wrapper = context_cell.at_css('details')
        tooltip_content = tooltip_wrapper&.at_css('span[role="tooltip"]')
        focusable_link = context_cell.at_css('a[aria-describedby]')

        expect(context_cell.text).to include("PR ##{run.source_pull_request_number}")
        expect(tooltip_wrapper).to be_present
        expect(tooltip_content).to be_present
        expect(tooltip_content.text).to include(source_pull_request.title)
        expect(focusable_link).to be_present
        expect(focusable_link["aria-describedby"]).to eq(tooltip_content["id"])
      end

      it "shows custom prompt context separately from the goal label" do
        goal_text = "Investigate the flaky deploy status check"
        run = create(:agent_run, :with_custom_prompt, project: project, goal: "create_pr",
          issue: nil, custom_prompt: goal_text)

        get agent_runs_path

        document = parsed_html
        goal_cell = goal_cell_for_run(document, run)
        context_cell = cell_for_run(document, run, "Context")

        expect(goal_cell.text).to include("PR Creation")
        expect(goal_cell.text).not_to include(goal_text)
        expect(context_cell.text).to include(goal_text)
        expect(context_cell.at_css("span[title]")["title"]).to eq(goal_text)
        expect(context_cell.at_css('details')).to be_present
      end

      it "shows a titleized fallback label for unexpected goal values" do
        run = create(:agent_run, :with_custom_prompt, project: project, custom_prompt: "Temporary goal")
        run.update_columns(goal: "some_new_goal")

        get agent_runs_path

        goal_cell = goal_cell_for_run(parsed_html, run)

        expect(goal_cell.text).to include("Some New Goal")
      end

      it "shows the runner column with the resolved runner name" do
        runner = create(:runner, user: project.effective_owner, runner_key: "codex")
        run = create(:agent_run, project: project, runner: runner, final_runner: runner.routing_key)

        get agent_runs_path

        document = parsed_html

        expect(column_index(document, "Runner")).not_to be_nil
        expect(cell_for_run(document, run, "Runner").text.squish).to eq(runner.display_name)
      end

      it "shows a fallback label when the final runner record is missing" do
        run = create(:agent_run, project: project, final_runner: "runner:999999")

        get agent_runs_path

        expect(cell_for_run(parsed_html, run, "Runner").text.squish).to eq("Deleted runner entry")
      end

      it "shows the final runner label for legacy fallback runs" do
        initial_runner = create(:runner, user: project.effective_owner, runner_key: "codex")
        run = create(:agent_run, project: project, runner: initial_runner, final_runner: "cursor")

        get agent_runs_path

        expect(cell_for_run(parsed_html, run, "Runner").text.squish).to eq(Runner.display_name_for("cursor"))
      end

      it "renders unsupported runner identifiers without error" do
        run = create(:agent_run, project: project, runner: nil, final_runner: "api", agent_type: "api")

        get agent_runs_path

        expect(response).to have_http_status(:ok)
        expect(cell_for_run(parsed_html, run, "Runner").text.squish).to eq("Api")
      end

      it "shows empty state when no runs exist" do
        get agent_runs_path
        expect(response.body).to include("No agent runs yet")
      end

      # @spec AGENT-RUNS-INDEX-001 AGENT-RUNS-INDEX-004
      it "shows only accessible multi-select filters with values in the available agent runs" do
        create(:agent_run, project: project, status: "completed", agent_type: "claude_code", goal: "create_pr")

        get agent_runs_path

        document = parsed_html
        expect(document.at_css("details[data-testid='agent-runs-filters']")["open"]).to be_nil
        expect(document.at_css("input[name='q[branch_name_or_temporal_workflow_id_cont]']")).to be_present
        expect(document.at_css("select[name='q[status_in][]'][multiple]")).to be_present
        expect(document.at_css("select[name='q[agent_type_in][]'][multiple]")).to be_present
        expect(document.at_css("select[name='q[goal_in][]'][multiple]")).to be_present
        expect(document.at_css("select[name='q[effective_runner_in][]'][multiple]")).to be_present
        expect(document.at_css("select[name='q[trigger_type_in][]'][multiple]")).to be_present
      end

      # @spec AGENT-RUNS-INDEX-001
      it "omits filters with no available values" do
        get agent_runs_path

        document = parsed_html
        expect(document.at_css("select[name='q[status_in][]']")).to be_nil
        expect(document.at_css("select[name='q[agent_type_in][]']")).to be_nil
        expect(document.at_css("select[name='q[goal_in][]']")).to be_nil
        expect(document.at_css("select[name='sort']")).to be_present
      end

      it "filters agent runs using Ransack q params" do
        matching_run = create(:agent_run, :with_git_context, project: project, branch_name: "feature/alpha")
        excluded_run = create(:agent_run, :with_git_context, project: project, branch_name: "fix/beta")

        get agent_runs_path, params: { q: { branch_name_cont: "alpha" } }

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(project_agent_run_path(project, matching_run))
        expect(response.body).not_to include(project_agent_run_path(project, excluded_run))
      end

      it "filters agent runs by goal type" do
        pr_run = create(:agent_run, project: project, goal: "create_pr")
        issue_run = create(:agent_run, :with_custom_prompt, project: project, goal: "create_issue")

        get agent_runs_path, params: { q: { goal_eq: "create_pr" } }

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(project_agent_run_path(project, pr_run))
        expect(response.body).not_to include(project_agent_run_path(project, issue_run))
      end

      # @spec AGENT-RUNS-INDEX-004
      it "composes multi-value categorical filters with the allowlisted text search" do
        matching_run = create(:agent_run, :with_git_context, project: project, status: "queued",
          agent_type: "codex", goal: "create_pr", trigger_type: "manual", branch_name: "feature/ransack-filters")
        second_match = create(:agent_run, :with_custom_prompt, project: project, status: "running",
          agent_type: "cursor", goal: "create_issue", trigger_type: "automatic", branch_name: "feature/ransack-filters")
        excluded_run = create(:agent_run, :with_git_context, project: project, status: "completed",
          agent_type: "codex", goal: "create_pr", trigger_type: "manual", branch_name: "feature/ransack-filters")

        get agent_runs_path, params: { q: {
          status_in: %w[queued running], agent_type_in: %w[codex cursor], goal_in: %w[create_pr create_issue],
          trigger_type_in: %w[manual automatic], branch_name_or_temporal_workflow_id_cont: "ransack-filters"
        } }

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(project_agent_run_path(project, matching_run))
        expect(response.body).to include(project_agent_run_path(project, second_match))
        expect(response.body).not_to include(project_agent_run_path(project, excluded_run))
        expect(response.body).to include("Active filters")
        expect(response.body).to include("Reset filters")
      end

      # @spec AGENT-RUNS-INDEX-005
      it "keeps all matching runs when queue sorting includes a finished status" do
        queued_run = create(:agent_run, project: project, status: "queued")
        completed_run = create(:agent_run, project: project, status: "completed")

        get agent_runs_path, params: { q: { status_in: %w[queued completed] }, sort: "queue" }

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(project_agent_run_path(project, queued_run))
        expect(response.body).to include(project_agent_run_path(project, completed_run))
      end

      # @spec AGENT-RUNS-INDEX-004
      it "retains filters in pagination URLs" do
        26.times { create(:agent_run, project: project, status: "completed") }

        get agent_runs_path, params: { q: { status_in: [ "completed" ] } }

        pagination_urls = parsed_html.css("nav a").filter_map { |link| link["href"] }
        expect(pagination_urls).to include(a_string_including("q%5Bstatus_in%5D%5B%5D=completed"))
      end

      it "shows named runner filter labels and omits unresolved routed ids" do
        kept_runner = create(:runner, user: project.effective_owner, runner_key: "opencode", name: "Kimi K2.5")
        create(:agent_run, project: project, final_runner: kept_runner.routing_key)
        create(:agent_run, project: project, final_runner: "runner:999999")
        kept_runner.discard!

        get agent_runs_path

        option_text = parsed_html.css('select[name="q[effective_runner_in][]"] option').map { |option| option.text.squish }

        expect(option_text).to include("Kimi K2.5")
        expect(option_text).not_to include("runner:999999")
      end

      it "shows the goal filter dropdown" do
        create(:agent_run, project: project, goal: "create_pr")

        get agent_runs_path

        goal_select = parsed_html.at_css("select[name='q[goal_in][]'][multiple]")
        expect(goal_select).to be_present
        expect(goal_select.css("option").map { |option| option["value"] }).to include("create_pr")
      end

      # @spec AGENT-RUNS-INDEX-004
      it "retains multi-select filters and search when sorting the filtered results" do
        matching_run = create(:agent_run, project: project, status: "completed", agent_type: "codex",
          goal: "create_pr", trigger_type: "manual", branch_name: "feature/sort-filtered")
        excluded_run = create(:agent_run, project: project, status: "running", agent_type: "cursor",
          goal: "create_issue", trigger_type: "automatic", branch_name: "feature/other")

        get agent_runs_path, params: { q: {
          status_in: [ "completed" ], agent_type_in: [ "codex" ], goal_in: [ "create_pr" ],
          effective_runner_in: [ matching_run.effective_runner ], trigger_type_in: [ "manual" ],
          branch_name_or_temporal_workflow_id_cont: "sort-filtered"
        } }

        sort_url = parsed_html.at_css("table thead a")["href"]
        get sort_url

        expect(response.body).to include(project_agent_run_path(project, matching_run))
        expect(response.body).not_to include(project_agent_run_path(project, excluded_run))
        expect(parsed_html.at_css("select[name='q[status_in][]'] option[value='completed']")["selected"]).to eq("selected")
        expect(parsed_html.at_css("input[name='q[branch_name_or_temporal_workflow_id_cont]']")["value"]).to eq("sort-filtered")
      end

      it "associates the sort label with the sort select" do
        get agent_runs_path

        expect(response.body).to match(/<label[^>]*for="sort"[^>]*>Sort<\/label>/)
        expect(response.body).to match(/<select[^>]*name="sort"[^>]*id="sort"[^>]*>/)
      end

      it "sorts agent runs ascending via Ransack sort params" do
        # Sequenced factory names can substring-collide ("Project 1" inside
        # "Project 10") and break String#index ordering assertions.
        other_project = create(:project, account: account, github_token: github_token, created_by: user,
          name: "Ascending Sort Newer Project")
        create(:agent_run, project: project, agent_type: "claude_code", status: "completed", created_at: 2.days.ago)
        create(:agent_run, project: other_project, agent_type: "claude_code", status: "completed", created_at: 1.day.ago)

        get agent_runs_path, params: { q: { s: "created_at asc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index(project.name)).to be < response.body.index(other_project.name)
      end

      it "sorts agent runs descending via Ransack sort params" do
        other_project = create(:project, account: account, github_token: github_token, created_by: user,
          name: "Descending Sort Newer Project")
        create(:agent_run, project: project, agent_type: "claude_code", status: "completed", created_at: 2.days.ago)
        create(:agent_run, project: other_project, agent_type: "claude_code", status: "completed", created_at: 1.day.ago)

        get agent_runs_path, params: { q: { s: "created_at desc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index(other_project.name)).to be < response.body.index(project.name)
      end

      it "shows issue link in context column for create_issue goal runs" do
        create(:agent_run, :with_created_issue, :completed, project: project)
        get agent_runs_path
        expect(response.body).to include("Issue #42")
        expect(response.body).to include("https://github.com/example/repo/issues/42")
      end

      it "shows linked issue in context column for create_pr goal runs" do
        issue = create(:issue, project: project, github_number: 7, title: "Context test")
        create(:agent_run, project: project, issue: issue, goal: "create_pr")
        get agent_runs_path
        expect(response.body).to include("#7")
      end

      it "links to PR in context column for review goal runs" do
        run = create(:agent_run, :review_goal, :completed, project: project)
        get agent_runs_path
        expected_url = "#{project.github_url}/pull/#{run.source_pull_request_number}"
        expect(response.body).to include("PR ##{run.source_pull_request_number}")
        expect(response.body).to include(expected_url)
      end

      it "shows review link in actions column when review_url is present" do
        create(:agent_run, :with_review, project: project)
        get agent_runs_path
        expect(response.body).to include("Review")
        expect(response.body).to include("https://github.com/example/repo/pull/10#pullrequestreview-123456")
      end

      it "shows PR link in actions column for completed create_pr runs" do
        create(:agent_run, :completed, project: project)
        get agent_runs_path
        expect(response.body).to include(">PR</a>")
        expect(response.body).to include("https://github.com/example/repo/pull/1")
      end

      it "does not show runs from other accounts" do
        other_account = create(:account)
        other_token = create(:github_token, :without_creator, account: other_account)
        other_project = create(:project, :without_creator, account: other_account, github_token: other_token)
        create(:agent_run, project: other_project, agent_type: "claude_code", status: "completed")

        get agent_runs_path
        expect(response.body).not_to include(other_project.name)
      end

      it "does not render the navbar pause indicator when the scheduler is running" do
        get agent_runs_path
        expect(response.body).not_to include("navbar-scheduler-paused")
      end

      it "renders the navbar pause indicator (desktop and mobile) when the scheduler is paused" do
        account.update!(scheduler_paused_at: Time.current)
        get agent_runs_path
        expect(response.body).to include("navbar-scheduler-paused")
        expect(response.body).to include("navbar-scheduler-paused-mobile")
      end

      context "when authorized to manage the account" do
        before { user.add_role(:admin, account) }

        it "shows the pause all button when scheduler is running" do
          get agent_runs_path
          expect(response.body).to include("Pause All")
          expect(response.body).to include(pause_scheduler_agent_runs_path)
        end

        it "shows the resume button and paused banner when scheduler is paused" do
          account.update!(scheduler_paused_at: Time.current)
          get agent_runs_path
          expect(response.body).to include("Resume Scheduler")
          expect(response.body).to include("Scheduler paused")
          expect(response.body).to include(resume_scheduler_agent_runs_path)
        end
      end

      context "without permission to manage the account" do
        before { user.add_role(:member, account) }

        it "does not render the pause all button when scheduler is running" do
          get agent_runs_path
          expect(response.body).not_to include("Pause All")
          expect(response.body).not_to include(pause_scheduler_agent_runs_path)
        end

        it "does not render the resume button when scheduler is paused but still shows the banner" do
          account.update!(scheduler_paused_at: Time.current)
          get agent_runs_path
          expect(response.body).not_to include("Resume Scheduler")
          expect(response.body).not_to include(resume_scheduler_agent_runs_path)
          expect(response.body).to include("Scheduler paused")
        end
      end
    end
  end

  describe "POST /agent_runs/pause_scheduler" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        post pause_scheduler_agent_runs_path
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as an admin" do
      before do
        user.add_role(:admin, account)
        sign_in user
      end

      it "marks the current account's scheduler as paused" do
        freeze_time do
          post pause_scheduler_agent_runs_path

          expect(account.reload.scheduler_paused_at).to eq(Time.current)
          expect(response).to redirect_to(agent_runs_path)
          expect(flash[:notice]).to include("paused")
        end
      end

      it "is idempotent when the scheduler is already paused" do
        original_time = 2.hours.ago
        account.update!(scheduler_paused_at: original_time)

        post pause_scheduler_agent_runs_path

        expect(account.reload.scheduler_paused_at).to be_within(1.second).of(original_time)
        expect(response).to redirect_to(agent_runs_path)
      end
    end

    context "when authenticated as a member without admin role" do
      before do
        user.add_role(:member, account)
        sign_in user
      end

      it "rejects the request" do
        post pause_scheduler_agent_runs_path

        expect(account.reload.scheduler_paused_at).to be_nil
        expect(response).to redirect_to(root_path)
        expect(flash[:alert]).to include("not authorized")
      end
    end
  end

  describe "POST /agent_runs/resume_scheduler" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        post resume_scheduler_agent_runs_path
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated as an admin" do
      before do
        user.add_role(:admin, account)
        sign_in user
      end

      it "clears the paused-at timestamp and enqueues the queue processor" do
        account.update!(scheduler_paused_at: 1.hour.ago)

        expect {
          post resume_scheduler_agent_runs_path
        }.to have_enqueued_job(ProcessRunQueueJob)

        expect(account.reload.scheduler_paused_at).to be_nil
        expect(response).to redirect_to(agent_runs_path)
        expect(flash[:notice]).to include("resumed")
      end

      # @spec MANUAL-RUN-RETRY-010
      it "re-arms manual issue recovery deferred while token recovery and the account scheduler were paused" do
        allow(ProjectWorkflowManager).to receive(:start_polling)
        account.update!(scheduler_paused_at: 1.hour.ago)
        recovery_project = create(:project, account:, github_token:, created_by: user,
          scheduler_paused_at: 30.minutes.ago,
          scheduler_pause_reason: "GitHub token '#{github_token.name}' failed validation: Bad credentials"
        )
        issue = create(:issue, project: recovery_project, paid_state: "failed", github_state: "open")
        run = create(:agent_run, :failed, project: recovery_project, issue:, goal: "create_pr", trigger_type: "manual", auto_pick: false)

        expect {
          AgentRuns::ManualIssueCreatePrRetryPolicy.new.schedule(run)
        }.not_to have_enqueued_job(RetryFailedManualIssueCreatePrJob)

        expect {
          expect(GithubTokens::AutoResumeProjects.call(github_token: github_token.reload)).to eq([ recovery_project.id ])
        }.not_to have_enqueued_job(RetryFailedManualIssueCreatePrJob)
        expect(OrchestrationDecision.order(:id).last.inputs.fetch("reason")).to eq("project_or_issue_paused")

        expect {
          post resume_scheduler_agent_runs_path
        }.to have_enqueued_job(RetryFailedManualIssueCreatePrJob).with(run.id, 1)
      end

      it "is a no-op when the scheduler is not paused" do
        expect {
          post resume_scheduler_agent_runs_path
        }.not_to have_enqueued_job(ProcessRunQueueJob)

        expect(account.reload.scheduler_paused_at).to be_nil
        expect(response).to redirect_to(agent_runs_path)
      end
    end

    context "when authenticated as a member without admin role" do
      before do
        user.add_role(:member, account)
        account.update!(scheduler_paused_at: 1.hour.ago)
        sign_in user
      end

      it "rejects the request" do
        original_time = account.scheduler_paused_at

        post resume_scheduler_agent_runs_path

        expect(account.reload.scheduler_paused_at).to be_within(1.second).of(original_time)
        expect(response).to redirect_to(root_path)
      end
    end
  end

  describe "GET /projects/:project_id/agent_runs" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        get project_agent_runs_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "renders the index page" do
        get project_agent_runs_path(project)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Agent Runs")
      end

      it "shows agent runs for the project" do
        run = create(:agent_run, project: project, agent_type: "claude_code", status: "completed")
        get project_agent_runs_path(project)
        expect(response.body).to include(project_agent_run_path(project, run))
      end

      it "shows empty state when no runs exist" do
        get project_agent_runs_path(project)
        expect(response.body).to include("No agent runs yet")
      end

      it "filters agent runs using Ransack q params" do
        matching_run = create(:agent_run, :with_git_context, project: project, branch_name: "feature/gamma")
        excluded_run = create(:agent_run, :with_git_context, project: project, branch_name: "fix/delta")

        get project_agent_runs_path(project), params: { q: { branch_name_cont: "gamma" } }

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(project_agent_run_path(project, matching_run))
        expect(response.body).not_to include(project_agent_run_path(project, excluded_run))
      end

      it "filters agent runs by goal type" do
        pr_run = create(:agent_run, project: project, goal: "create_pr")
        issue_run = create(:agent_run, :with_custom_prompt, project: project, goal: "create_issue")

        get project_agent_runs_path(project), params: { q: { goal_eq: "create_pr" } }

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(project_agent_run_path(project, pr_run))
        expect(response.body).not_to include(project_agent_run_path(project, issue_run))
      end

      # @spec AGENT-RUNS-INDEX-004
      it "filters only this project with multi-value filters and searchable run text" do
        matching_run = create(:agent_run, :with_git_context, project: project, status: "queued",
          goal: "create_pr", branch_name: "feature/project-ransack")
        excluded_run = create(:agent_run, :with_git_context, project: project, status: "completed",
          goal: "create_pr", branch_name: "feature/project-ransack")
        other_project = create(:project, account: account, github_token: github_token, created_by: user)
        other_run = create(:agent_run, :with_git_context, project: other_project, status: "queued",
          goal: "create_pr", branch_name: "feature/project-ransack")

        get project_agent_runs_path(project), params: { q: {
          status_in: %w[queued running], goal_in: [ "create_pr" ], branch_name_or_temporal_workflow_id_cont: "project-ransack"
        } }

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(project_agent_run_path(project, matching_run))
        expect(response.body).not_to include(project_agent_run_path(project, excluded_run))
        expect(response.body).not_to include(project_agent_run_path(other_project, other_run))
      end

      it "sorts agent runs via Ransack sort params" do
        older_run = create(:agent_run, project: project, agent_type: "claude_code", status: "completed", created_at: 2.days.ago)
        newer_run = create(:agent_run, project: project, agent_type: "cursor", status: "completed", created_at: 1.day.ago)

        get project_agent_runs_path(project), params: { q: { s: "created_at asc" } }

        expect(response).to have_http_status(:ok)
        expect(response.body.index(project_agent_run_path(project, older_run))).to be < response.body.index(project_agent_run_path(project, newer_run))
      end

      it "shows issue link in context column for create_issue goal runs" do
        create(:agent_run, :with_created_issue, :completed, project: project)
        get project_agent_runs_path(project)
        expect(response.body).to include("Issue #42")
        expect(response.body).to include("https://github.com/example/repo/issues/42")
      end

      it "shows linked issue in context column for create_pr goal runs" do
        issue = create(:issue, project: project, github_number: 7, title: "Context test")
        create(:agent_run, project: project, issue: issue, goal: "create_pr")
        get project_agent_runs_path(project)
        expect(response.body).to include("#7")
      end

      it "links to PR in context column for review goal runs" do
        run = create(:agent_run, :review_goal, :completed, project: project)
        get project_agent_runs_path(project)
        expected_url = "#{project.github_url}/pull/#{run.source_pull_request_number}"
        expect(response.body).to include("PR ##{run.source_pull_request_number}")
        expect(response.body).to include(expected_url)
      end

      it "shows review link in actions column when review_url is present" do
        create(:agent_run, :with_review, project: project)
        get project_agent_runs_path(project)
        expect(response.body).to include("Review")
        expect(response.body).to include("https://github.com/example/repo/pull/10#pullrequestreview-123456")
      end

      it "shows the runner column with the resolved runner name" do
        runner = create(:runner, user: project.effective_owner, runner_key: "cursor")
        run = create(:agent_run, project: project, runner: runner, final_runner: runner.routing_key)

        get project_agent_runs_path(project)

        document = parsed_html

        expect(column_index(document, "Runner")).not_to be_nil
        expect(cell_for_run(document, run, "Runner").text.squish).to eq(runner.display_name)
      end

      it "shows the final runner label for legacy fallback runs" do
        initial_runner = create(:runner, user: project.effective_owner, runner_key: "codex")
        run = create(:agent_run, project: project, runner: initial_runner, final_runner: "cursor")

        get project_agent_runs_path(project)

        expect(cell_for_run(parsed_html, run, "Runner").text.squish).to eq(Runner.display_name_for("cursor"))
      end

      it "renders unsupported runner identifiers without error" do
        run = create(:agent_run, project: project, runner: nil, final_runner: "api", agent_type: "api")

        get project_agent_runs_path(project)

        expect(response).to have_http_status(:ok)
        expect(cell_for_run(parsed_html, run, "Runner").text.squish).to eq("Api")
      end

      it "shows PR link in actions column for completed create_pr runs" do
        create(:agent_run, :completed, project: project)
        get project_agent_runs_path(project)
        expect(response.body).to include(">PR</a>")
        expect(response.body).to include("https://github.com/example/repo/pull/1")
      end

      it "does not show runs from other accounts" do
        other_account = create(:account)
        other_token = create(:github_token, :without_creator, account: other_account)
        other_project = create(:project, :without_creator, account: other_account, github_token: other_token)
        get project_agent_runs_path(other_project)
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "GET /projects/:project_id/agent_runs/:id" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        agent_run = create(:agent_run, project: project)
        get project_agent_run_path(project, agent_run)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      # @spec MODEL-SELECTION-006
      it "displays the pinned model before a selection exists" do
        run = create(:agent_run, project:, requested_model: "pinned-model", requested_model_source: "explicit")
        get project_agent_run_path(project, run)
        expect(response.body).to include("Requested Model", "pinned-model")
      end

      it "shows agent run details" do
        agent_run = create(:agent_run, project: project, agent_type: "claude_code", status: "running")
        get project_agent_run_path(project, agent_run)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Agent Run ##{agent_run.id}")
        expect(response.body).to include("Claude Code")
      end

      # @spec RUNNER-FALLBACK-023
      it "shows the model an attempt requested when agent-harness reported none" do
        agent_run = create(:agent_run, :completed, project: project, final_runner: "codex",
          runners_attempted: [ { "runner" => "codex", "success" => true,
            "request_model_id" => "gpt-6-astra", "resolved_model_id" => "gpt-5-mini" } ])

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("(requested gpt-6-astra)")
        expect(response.body).not_to include("(planned")
      end

      # @spec NO-OUTPUT-ISSUE-008
      it "shows persisted main-agent executions instead of the legacy iteration counter" do
        agent_run = create(:agent_run, :completed, project: project, iterations: 0,
          runners_attempted: [ { "runner" => "codex", "success" => true,
            "execution_kind" => "main_agent", "output_chars" => 250 } ])

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Main agent executions")
        expect(response.body).to include(">1</dd>")
      end

      # @spec QUEUE-TIER-012
      it "shows a recorded admission denial reason for a queued run" do
        agent_run = create(:agent_run, :queued, project: project, queue_entered_at: 5.minutes.ago)
        ExecutionAuditEvents::Lifecycle.record(event_name: "execution.rejected", actor_id: "scheduler",
          agent_run: agent_run, metadata: { reason: "insufficient_docker_capacity" })

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Latest scheduler admission was denied: Insufficient docker capacity.")
        expect(response.body).not_to include("Scheduler admission has not been observed yet.")
      end

      # @spec QUEUE-TIER-012
      it "shows unobserved admission status for a queued run without a recorded denial" do
        agent_run = create(:agent_run, :queued, project: project, queue_entered_at: 5.minutes.ago)

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Scheduler admission has not been observed yet.")
        expect(response.body).not_to include("Latest scheduler admission was denied")
      end

      # @spec TIME-LIMIT-RECOVERY-007
      it "shows the remaining allowance and grant action for a time-limit-stopped run" do
        issue = create(:issue, project:)
        agent_run = create(:agent_run, :timeout, project:, issue:, goal: "create_pr",
          guardrail_violation_type: "time_limit")

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Time-limit recovery allowance: 1 of 1 remaining")
        expect(response.body).to include("Grant one fresh attempt")
      end

      # @spec TIME-LIMIT-RECOVERY-007
      it "shows the exhausted allowance and the recorded decision after a grant" do
        issue = create(:issue, project:)
        agent_run = create(:agent_run, :timeout, project:, issue:, goal: "create_pr",
          guardrail_violation_type: "time_limit")
        AgentRuns::GrantTimeLimitRecovery.call(issue:, agent_run:, actor: user)

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Time-limit recovery allowance: 0 of 1 remaining")
        expect(response.body).to include("Granted by #{user.email}")
        expect(response.body).not_to include("Grant one fresh attempt")
      end

      # @spec TIME-LIMIT-RECOVERY-007
      it "does not show the time-limit recovery section for a run that did not stop on the guardrail" do
        agent_run = create(:agent_run, :failed, project:)

        get project_agent_run_path(project, agent_run)

        expect(response.body).not_to include("Time-limit recovery allowance")
      end

      # @spec LAYERED-VERIFY-015 LAYERED-VERIFY-024
      it "shows a layered-verification audit coverage report" do
        obligation = create(:layered_verification_obligation, project:, external_identity: "PAYMENTS-017")
        agent_run = create(:agent_run, :completed, project:, goal: "layered_verification_audit",
          external_metadata: { "layered_verification" => { "coverage" => {} } })
        result = create(:layered_verification_check_result, obligation:, agent_run:,
          execution_state: "completed", obligation_coverage: "supported")
        agent_run.update!(external_metadata: { "layered_verification" => {
            "coverage" => { obligation.id.to_s => {
              "obligation_coverage" => "supported", "check_result_ids" => [ result.id ]
            } }
          } })

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Verification coverage", "PAYMENTS-017", "Supported")
        expect(response.body).to include("Check result ##{result.id}", "Completed")
      end

      it "masks the auth refresh token input when a browser auth URL is available" do
        agent_run = create(:agent_run, :auth_expired, project: project, auth_provider: "claude")
        without_partial_double_verification do
          allow(AgentHarness).to receive(:respond_to?).and_call_original
          allow(AgentHarness).to receive(:respond_to?).with(:refresh_auth).and_return(true)
          allow(AgentHarness).to receive(:respond_to?).with(:auth_url).and_return(true)
          allow(AgentHarness).to receive(:auth_url).with(:claude).and_return("https://example.com/auth")
        end

        get project_agent_run_path(project, agent_run)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include('type="password"')
        expect(response.body).to include('name="auth_token"')
        expect(response.body).to include('autocomplete="off"')
        expect(response.body).to include('spellcheck="false"')
      end

      it "shows auth-expired details when the runner cannot generate an auth URL" do
        agent_run = create(:agent_run, :auth_expired, project: project, agent_type: "codex", auth_provider: "codex")
        without_partial_double_verification do
          allow(AgentHarness).to receive(:respond_to?).and_call_original
          allow(AgentHarness).to receive(:respond_to?).with(:refresh_auth).and_return(true)
          allow(AgentHarness).to receive(:respond_to?).with(:auth_url).and_return(true)
          allow(AgentHarness).to receive(:auth_url)
            .with(:codex)
            .and_raise(NotImplementedError, "Runner codex uses api_key auth and does not support OAuth URL generation")
        end

        get project_agent_run_path(project, agent_run)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Paid cannot generate a browser login URL")
        expect(response.body).to include("Codex")
      end

      it "shows the run timeline when phase data exists" do
        agent_run = create(:agent_run, :completed, project: project)
        create(:agent_run_phase, agent_run: agent_run, phase_key: "prepare_pr_prompt", phase_group: "prompt")
        create(:agent_run_phase, agent_run: agent_run, phase_key: "run_agent", phase_group: "agent")

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Run Timeline")
        expect(response.body).to include("Run Agent")
        expect(response.body).to include("Prepare PR Prompt")
      end

      it "shows the empty timeline state when no phase data exists" do
        agent_run = create(:agent_run, :completed, project: project)

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Run Timeline")
        expect(response.body).to include("Phase timing will appear here once this run records lifecycle events.")
        expect(response.body).not_to include("Run Agent")
      end

      it "shows issue details when attached" do
        issue = create(:issue, project: project, github_number: 42, title: "Fix the bug")
        agent_run = create(:agent_run, project: project, issue: issue)
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("#42")
        expect(response.body).to include("Fix the bug")
      end

      it "shows PR link when available" do
        agent_run = create(:agent_run, :completed, project: project)
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("Pull Request Created")
        expect(response.body).to include(agent_run.pull_request_url)
      end

      it "shows review link when available" do
        agent_run = create(:agent_run, :with_review, project: project)
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("Review Posted")
        expect(response.body).to include(agent_run.review_url)
      end

      it "shows error message when run failed" do
        agent_run = create(:agent_run, :failed, project: project)
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("Error")
        expect(response.body).to include(agent_run.error_message)
      end

      it "renders an actionable feature-hold cancellation reason without an internal design ID" do # @spec FEATURE-APPROVAL-023
        reason = "This feature is awaiting approval and release. Approve and release the feature to start this run."
        agent_run = create(:agent_run, :cancelled, project: project, error_message: reason)

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include(reason)
        expect(response.body).not_to match(/RDR-\d{3}/)
      end

      it "shows the egress policy snapshot recorded for the run" do
        agent_run = create(:agent_run, project: project, external_metadata: {
          "egress_policy" => {
            "mode" => "enforced",
            "egress_profile" => "standard",
            "snapshot_at" => "2026-08-19T00:00:00Z",
            "required_destinations" => [
              { "host" => "secrets-proxy.paid.internal", "source" => "platform" }
            ],
            "destinations" => [
              { "host" => "api.example.com", "source" => "tenant", "source_kind" => "tenant_account", "entry_id" => 42 }
            ]
          }
        })

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Egress Policy")
        expect(response.body).to include("Mode: Enforced")
        expect(response.body).to include("secrets-proxy.paid.internal")
        expect(response.body).to include("api.example.com")
        expect(response.body).to include("entry #42")
      end

      it "shows a placeholder when a denied event exists without a policy snapshot" do
        agent_run = create(:agent_run, project: project, external_metadata: {})
        create(:egress_security_event, account: account, project: project, agent_run: agent_run)

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Egress policy snapshot was not recorded for this run.")
      end

      it "shows denied and redacted egress security events for the run" do
        agent_run = create(:agent_run, project: project)
        create(:egress_security_event, :redacted_extraction,
          account: account, project: project, agent_run: agent_run,
          destination_host: "leaky.example.com", matched_rule: "request body contained high-entropy token")
        create(:egress_security_event,
          account: account, project: project, agent_run: agent_run,
          destination_host: "blocked.example.com", matched_rule: "host not in allowlist")

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Denied Egress")
        expect(response.body).to include("2 events")
        expect(response.body).to include("leaky.example.com")
        expect(response.body).to include("blocked.example.com")
        expect(response.body).to include("request body contained high-entropy token")
        expect(response.body).to include("token fingerprint sha256:deadbeef")
      end

      it "shows the total denied event count even when more events exist than the displayed table limit" do
        agent_run = create(:agent_run, project: project)
        create_list(:egress_security_event, 55, account: account, project: project, agent_run: agent_run)

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("55 events")
      end

      it "excludes allowlist_match events from the displayed table and count" do
        agent_run = create(:agent_run, project: project)
        create(:egress_security_event,
          account: account, project: project, agent_run: agent_run,
          destination_host: "blocked.example.com")
        create_list(:egress_security_event, 3, :allowlist_match,
          account: account, project: project, agent_run: agent_run,
          destination_host: "allowed.example.com")

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("1 event")
        expect(response.body).not_to include("allowed.example.com")
      end

      it "shows an empty state when a policy snapshot exists but no events were recorded" do
        agent_run = create(:agent_run, :completed, project: project, external_metadata: {
          "egress_policy" => { "mode" => "enforced" }
        })

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("No denied or redacted events recorded for this run.")

        heading = parsed_html.css("h2").find { |node| node.text.squish == "Denied Egress & Redacted Events" }
        section = heading.ancestors("div").find { |node| node["class"].to_s.include?("rounded-lg") }

        expect(section["class"]).to include("bg-white")
        expect(section["class"]).not_to include("amber")
      end

      it "shows retry runner options for configured providers" do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude cursor])
        project.effective_owner.runners.create!(runner_key: "cursor")
        agent_run = create(:agent_run, :failed, project: project, agent_type: "claude_code")

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include('select name="runner"')
        expect(response.body).to include("Anthropic Claude CLI (current)")
        expect(response.body).to include("Cursor AI")
        expect(response.body).to include('select name="container_host"')
      end

      it "marks only one retry option current for legacy runs without runner_id" do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude opencode])
        owner = project.effective_owner
        api_key = create(:provider_api_key, user: owner, api_service_type: "openrouter")
        create_opencode_runner_entry(user: owner, api_key: api_key, name: "Kimi K2.5", model: "moonshotai/kimi-k2-0905")
        create_opencode_runner_entry(user: owner, api_key: api_key, name: "Opus via OpenCode", model: "anthropic/claude-opus-4.1")
        agent_run = create(:agent_run, :failed, project: project, agent_type: "opencode", runner: nil)

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Kimi K2.5 (current)")
        expect(response.body).to include("Opus via OpenCode")
        expect(response.body.scan("(current)").size).to eq(1)
      end

      it "shows a single retry button when no alternate providers are configured" do
        agent_run = create(:agent_run, :failed, project: project, agent_type: "claude_code")

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include('input type="submit"')
        expect(response.body).to include('value="Retry"')
        expect(response.body).to include('select name="runner"')
        expect(response.body).to include("Anthropic Claude CLI (current)")
      end

      it "shows a deleted runner entry label for missing routed fallback attempts" do
        agent_run = create(
          :agent_run,
          :failed,
          project: project,
          final_runner: "runner:999999",
          runner_switches: 1,
          runners_attempted: [
            { "runner" => "runner:999999", "success" => false, "error_type" => "rate_limited" }
          ]
        )

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include(ApplicationHelper::MISSING_RUNNER_ENTRY_LABEL)
        expect(response.body).not_to include("Runner:999999")
      end

      it "normalizes legacy final_runner aliases in the header runner label" do
        agent_run = create(:agent_run, :completed, project: project, runner: nil,
          agent_type: "claude_code", final_runner: "claude_code")

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include(Runner.display_name_for("claude"))
        expect(response.body).not_to include(">Claude Code<")
      end

      it "shows metrics" do
        agent_run = create(:agent_run, :completed, :with_metrics, project: project, runners_attempted: [
          { "runner" => "claude", "success" => true, "output_chars" => 250 }
        ])
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("Main agent executions")
        expect(response.body).to match(/Main agent executions.*?>\s*1\s*<\/dd>/m)
        expect(response.body).to include("Duration")
        expect(response.body).to include("Tokens")
        expect(response.body).to include("Cost")
      end

      it "shows runner section with active runner name" do
        owner = project.effective_owner
        runner = owner.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        agent_run = create(:agent_run, :running, project: project, agent_type: "claude_code", runner: runner)
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("Active Runner")
        expect(response.body).to include(runner.display_name)
      end

      it "shows fallback badge and originally requested runner when fallback occurred" do
        owner = project.effective_owner
        initial_runner = owner.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        fallback_runner = owner.runners.create!(runner_key: "cursor", auth_type: "subscription")
        agent_run = create(
          :agent_run,
          :completed,
          project: project,
          agent_type: "claude_code",
          runner: initial_runner,
          final_runner: fallback_runner.routing_key,
          runner_switches: 1,
          runners_attempted: [
            { "runner" => initial_runner.routing_key, "success" => false, "error_type" => "rate_limited" },
            { "runner" => fallback_runner.routing_key, "success" => true }
          ]
        )
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("Fallback")
        expect(response.body).to include("Originally Requested")
        expect(response.body).to include("Runner Switches")
      end

      it "shows runner attempt error details in the fallback panel" do
        owner = project.effective_owner
        initial_runner = owner.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        fallback_runner = create_opencode_fallback_runner(user: owner, name: "Kimi K2", model: "moonshotai/kimi-k2-0905")
        agent_run = create(
          :agent_run,
          :failed,
          project: project,
          agent_type: "claude_code",
          runner: initial_runner,
          runner_switches: 1,
          runners_attempted: [
            runner_attempt(initial_runner.routing_key, "rate_limited", "Skipped due to cached rate limit until 2026-04-30T05:59:15Z"),
            runner_attempt(fallback_runner.routing_key, "error", "Configuration is invalid at /home/agent/.config/opencode/opencode.json")
          ]
        )

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Skipped due to cached rate limit until 2026-04-30T05:59:15Z")
        expect(response.body).to include("Configuration is invalid at /home/agent/.config/opencode/opencode.json")
      end

      it "shows runner attempts even when no fallback switch occurred" do
        owner = project.effective_owner
        initial_runner = owner.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        agent_run = create(
          :agent_run,
          :failed,
          project: project,
          agent_type: "claude_code",
          runner: initial_runner,
          runner_switches: 0,
          runners_attempted: [
            runner_attempt(initial_runner.routing_key, "rate_limited", "Skipped due to cached rate limit until 2026-04-30T05:59:15Z")
          ]
        )

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Runner Attempts")
        expect(response.body).to include("1 attempt")
        expect(response.body).to include(initial_runner.display_name)
        expect(response.body).to include("Skipped due to cached rate limit until 2026-04-30T05:59:15Z")
        expect(response.body).not_to include(ApplicationHelper::MISSING_RUNNER_ENTRY_LABEL)
      end

      it "shows auth type in runner section when runner record exists" do
        owner = project.effective_owner
        runner = owner.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        agent_run = create(:agent_run, :completed, project: project, runner: runner)
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("Auth Type")
        expect(response.body).to include("Subscription")
      end

      it "shows quality scores when quality metrics exist" do
        agent_run = create(:agent_run, :completed, project: project)
        create(:quality_metric, agent_run: agent_run, composite_score: 0.85)

        get project_agent_run_path(project, agent_run)

        expect(response.body).to include("Quality Scores")
        expect(response.body).to include("85.0%")
      end

      it "does not show quality scores when no quality metrics exist" do
        agent_run = create(:agent_run, :completed, project: project)

        get project_agent_run_path(project, agent_run)

        expect(response.body).not_to include("Quality Scores")
      end

      it "shows git details when available" do
        agent_run = create(:agent_run, :with_git_context, project: project)
        get project_agent_run_path(project, agent_run)
        expect(response.body).to include("agent/feature-implementation")
      end

      it "does not show runs from other accounts" do
        # @spec EXECUTION-ISOLATION-005
        other_account = create(:account)
        other_token = create(:github_token, :without_creator, account: other_account)
        other_project = create(:project, :without_creator, account: other_account, github_token: other_token)
        other_run = create(:agent_run, project: other_project)
        get project_agent_run_path(other_project, other_run)
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "GET /projects/:project_id/agent_runs/new" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        get new_project_agent_run_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "renders the trigger form" do
        get new_project_agent_run_path(project)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Trigger Agent Run")
        expect(response.body).to include("Claude")
      end

      it "adds extra mobile bottom spacing for the floating chat button" do
        get new_project_agent_run_path(project)

        doc = Nokogiri::HTML(response.body)
        container = doc.at_css("main > div.mx-auto.max-w-2xl")

        expect(container).not_to be_nil
        expect(container["class"]).to include("pb-28")
        expect(container["class"]).to include("sm:pb-8")
      end

      it "includes goal-toggle Stimulus wiring" do
        create(:issue, :pull_request, project: project, github_number: 20, title: "Wiring PR")
        get new_project_agent_run_path(project)
        body = response.body
        expect(body).to include('data-controller="goal-toggle"')
        expect(body).to include('data-action="change->goal-toggle#toggle"')
        expect(body).to include('data-goal-toggle-target="issueSection"')
        expect(body).to include('data-goal-toggle-target="prSection"')
        expect(body).to include('data-goal-toggle-target="prTable"')

        doc = Nokogiri::HTML(body)
        pr_table = doc.at_css('[data-goal-toggle-target="prTable"]')
        expect(pr_table).not_to be_nil
        expect(pr_table["class"].to_s).not_to include("hidden")
      end

      it "shows all open issues in dropdown regardless of paid_state" do
        create(:issue, project: project, github_number: 10, title: "Open issue", github_state: "open", paid_state: "new")
        create(:issue, project: project, github_number: 11, title: "Closed issue", github_state: "closed", paid_state: "new")
        create(:issue, project: project, github_number: 12, title: "In progress issue", github_state: "open", paid_state: "in_progress")
        get new_project_agent_run_path(project)
        expect(response.body).to include("Open issue")
        expect(response.body).not_to include("Closed issue")
        expect(response.body).to include("In progress issue")
      end

      it "shows message when no issues available" do
        get new_project_agent_run_path(project)
        expect(response.body).to include("No actionable open issues found")
      end

      it "shows open PRs in dropdown" do
        create(:issue, :pull_request, project: project, github_number: 20, title: "Open PR")
        create(:issue, :pull_request, :closed, project: project, github_number: 21, title: "Closed PR")
        get new_project_agent_run_path(project)
        expect(response.body).to include("Open PR")
        expect(response.body).not_to include("Closed PR")
      end

      it "shows message when no PRs available" do
        get new_project_agent_run_path(project)
        expect(response.body).to include("No open pull requests found")
      end

      it "pre-selects issue when issue_id param is present" do
        issue = create(:issue, project: project, github_number: 10, title: "Preselected issue", github_state: "open", paid_state: "new")
        get new_project_agent_run_path(project, issue_id: issue.id)
        expect(response.body).to include("selected")
        expect(response.body).to include("Preselected issue")
      end

      it "disables issues with an open paid-generated PR in the dropdown" do
        issue = create(:issue, project: project, github_number: 10, title: "Has paid PR", github_state: "open", paid_state: "new")
        pr = create(:issue, :pull_request, project: project, github_number: 77,
          github_state: "open", parent_issue: issue)
        create(:agent_run, :completed, project: project, issue: issue,
          pull_request_number: pr.github_number,
          pull_request_url: pr.github_url)

        get new_project_agent_run_path(project)

        doc = Nokogiri::HTML(response.body)
        option = doc.at_css("select#issue_id option[value='#{issue.id}']")
        expect(option).to be_present
        expect(option["disabled"]).to eq("disabled")
        expect(option.text).to include("open paid PR")
      end

      it "pre-selects PR when pull_request_id param is present" do
        pr = create(:issue, :pull_request, project: project, github_number: 30, title: "Preselected PR")
        get new_project_agent_run_path(project, pull_request_id: pr.id)
        expect(response.body).to include("selected")
        expect(response.body).to include("Preselected PR")
      end

      it "exposes goal-specific runner defaults to the goal toggle controller" do
        owner = project.created_by
        codex = owner.runners.create!(
          runner_key: "codex",
          auth_type: "subscription",
          enabled_for_agent_runs: true,
          enabled_for_fallback: true
        )
        owner.settings.update!(default_agent_runners_by_goal: { "review" => codex.routing_key })

        get new_project_agent_run_path(project)

        doc = Nokogiri::HTML(response.body)
        form = doc.at_css("form[data-controller='goal-toggle']")
        defaults = JSON.parse(form["data-goal-toggle-runner-defaults-value"])
        runner = form.at_css("#runner")

        expect(defaults["create_pr"]).to eq(owner.settings.default_runner_identifier_for_goal("create_pr"))
        expect(defaults["review"]).to eq(codex.routing_key)
        expect(runner["data-goal-toggle-target"]).to eq("runnerSelect")
        expect(runner["data-action"]).to include("change->goal-toggle#runnerChanged")
      end

      it "defaults to Inherit in the runner dropdown" do
        owner = project.created_by
        codex = owner.runners.create!(
          runner_key: "codex",
          auth_type: "subscription",
          enabled_for_agent_runs: true,
          enabled_for_fallback: true
        )
        owner.settings.update!(default_agent_runners_by_goal: { "review" => codex.routing_key })

        get new_project_agent_run_path(project, goal: "review")

        doc = Nokogiri::HTML(response.body)
        runner_select = doc.at_css("#runner")
        selected_option = runner_select.at_css("option[selected]")

        expect(selected_option["value"]).to eq("")
        expect(selected_option.text.strip).to eq("Inherit (from runner settings)")
      end

      it "renders enhance_issue as a selectable goal with the issue picker active" do
        issue = create(:issue, project: project, github_number: 44, title: "Needs context", github_state: "open")
        create(:issue, :pull_request, project: project, github_number: 45, title: "Open PR")

        get new_project_agent_run_path(project, goal: "enhance_issue")

        doc = Nokogiri::HTML(response.body)
        enhance_goal = doc.at_css("input[type='radio'][name='goal'][value='enhance_issue']")
        issue_table = doc.at_css('[data-goal-toggle-target="issueTable"]')
        issue_dropdown = doc.at_css('[data-goal-toggle-target="issueDropdown"]')
        pr_section = doc.at_css('[data-goal-toggle-target="prSection"]')

        expect(enhance_goal).to be_present
        expect(enhance_goal["checked"]).to eq("checked")
        expect(issue_table["hidden"]).to be_nil
        expect(issue_table.text).to include("Needs context")
        expect(issue_table.at_css("input[type='checkbox'][name='issue_ids[]'][value='#{issue.id}']")).to be_present
        expect(issue_dropdown.attribute("hidden")).to be_present
        expect(pr_section.attribute("hidden")).to be_present
      end

      it "exposes the docker host options URL to the goal toggle controller" do
        get new_project_agent_run_path(project)

        doc = Nokogiri::HTML(response.body)
        form = doc.at_css("form[data-controller='goal-toggle']")
        url = form["data-goal-toggle-docker-host-options-url-value"]

        expect(url).to eq(docker_host_options_project_agent_runs_path(project, format: :json))

        docker_host_select = form.at_css("select[name='container_host']")
        expect(docker_host_select["data-goal-toggle-target"]).to eq("dockerHostSelect")
      end
    end
  end

  describe "GET /projects/:project_id/agent_runs/docker_host_options" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        get docker_host_options_project_agent_runs_path(project)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "keeps a refreshable managed Codex connection eligible in the host picker" do # @spec SUBSCRIPTION-RUNNER-AUTH-023
        create_placement_ready_remote_host(project: project, identifier: "remote-host")
        codex = configure_codex_create_pr_default!(project)
        project.account.runner_credentials.for_runner("codex").update_all(expires_at: 1.minute.ago)
        allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(true)

        get docker_host_options_project_agent_runs_path(project, runner: codex.routing_key, format: :json)

        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body).fetch("options").map(&:last)).to include("remote-host")
      end

      it "does not impose the managed materializer registry on a Cursor connection" do
        create_placement_ready_remote_host(project: project, identifier: "remote-host")
        cursor = create(:runner, user: project.created_by, runner_key: "cursor", auth_type: "subscription")

        get docker_host_options_project_agent_runs_path(project, runner: cursor.routing_key, format: :json)

        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body).fetch("options").map(&:last)).to include("remote-host")
      end

      it "returns the docker host options filtered by the supplied runner" do
        create_placement_ready_remote_host(project: project, identifier: "remote-host")
        codex = configure_codex_create_pr_default!(project)

        get docker_host_options_project_agent_runs_path(project, runner: codex.routing_key, format: :json)

        expect(response).to have_http_status(:ok)
        payload = JSON.parse(response.body)
        identifiers = payload.fetch("options").map(&:last)
        labels = payload.fetch("options").map(&:first)

        expect(identifiers).to include("", "remote-host")
        expect(labels.first).to eq("Inherit saved placement preference")
      end

      # @spec SUBSCRIPTION-RUNNER-AUTH-006
      it "keeps remote host options when an older fresh Codex credential is usable" do
        create_placement_ready_remote_host(project: project, identifier: "remote-host")
        codex = configure_codex_create_pr_default!(project)
        token = file_fixture("codex_auth_valid.json").read
        create(:runner_credential, account: project.account, created_by: project.created_by,
          runner_key: "codex", auth_kind: "oauth_token", token: token)
        create(:runner_credential, account: project.account, created_by: project.created_by,
          runner_key: "codex", auth_kind: "oauth_token", token: token, expires_at: 1.minute.ago)
        allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(false)

        get docker_host_options_project_agent_runs_path(project, runner: codex.routing_key, format: :json)

        expect(JSON.parse(response.body).fetch("options").map(&:last)).to include("remote-host")
      end

      # @spec CONTAINER-RUNTIME-030
      it "keeps proxy-restricted remote hosts eligible when only the restricted network is ready" do
        create_placement_ready_remote_host(project: project, identifier: "proxy-ready-host",
          required_infra_network_status: "unknown")
        codex = configure_codex_create_pr_default!(project, auth_type: "api_key")

        get docker_host_options_project_agent_runs_path(project, runner: codex.routing_key, format: :json)

        expect(response).to have_http_status(:ok)
        identifiers = JSON.parse(response.body).fetch("options").map(&:last)
        expect(identifiers).to include("", "proxy-ready-host")
      end

      # @spec EXEC-DISABLE-004
      it "omits backend-disabled hosts from the returned options" do
        disabled_host = create_placement_ready_remote_host(project: project, identifier: "disabled-host")
        create_placement_ready_remote_host(project: project, identifier: "healthy-host")
        codex = configure_codex_create_pr_default!(project)
        create(:execution_control, :backend_scope, :enabled, docker_host: disabled_host)

        get docker_host_options_project_agent_runs_path(project, runner: codex.routing_key, format: :json)

        expect(response).to have_http_status(:ok)
        identifiers = JSON.parse(response.body).fetch("options").map(&:last)
        expect(identifiers).to include("", "healthy-host")
        expect(identifiers).not_to include("disabled-host")
      end

      it "reports the project/account preferred host when it is eligible for the runner" do
        create_placement_ready_remote_host(project: project, identifier: "preferred-host")
        codex = configure_codex_create_pr_default!(project)
        project.account.tenant_setting!.update!(
          preferred_docker_host_identifier: "preferred-host",
          docker_host_fallback_behavior: "first_healthy"
        )

        get docker_host_options_project_agent_runs_path(project, runner: codex.routing_key, format: :json)

        payload = JSON.parse(response.body)
        expect(payload.fetch("selected_host_identifier")).to eq("preferred-host")
      end

      it "leaves the saved preference out when it is ineligible for the runner" do
        create(:docker_host, :local, account: project.account,
          identifier: "local-only", display_name: "Local Only",
          readiness_status: "ready", image_status: "ready", required_network_status: "ready")
        create_placement_ready_remote_host(project: project, identifier: "remote-only")
        project.account.tenant_setting!.update!(
          preferred_docker_host_identifier: "remote-only",
          docker_host_fallback_behavior: "first_healthy"
        )
        owner = project.created_by
        claude_runner = owner.runners.find_by(runner_key: "claude", auth_type: "subscription")
        # Missing managed credentials cannot authenticate on either host.
        claude_runner.runner_credentials.destroy_all
        claude_runner.update!(auth_type: "subscription")

        get docker_host_options_project_agent_runs_path(project, runner: claude_runner.routing_key, format: :json)

        payload = JSON.parse(response.body)
        identifiers = payload.fetch("options").map(&:last)
        expect(identifiers).not_to include("remote-only")
        expect(payload.fetch("selected_host_identifier")).to be_nil
      end
    end
  end

  describe "GET /projects/:project_id/agent_runs/:id/provenance" do
    before { sign_in user }

    it "renders the provenance page" do
      agent_run = create(:agent_run, project: project, agent_type: "claude_code")

      get provenance_project_agent_run_path(project, agent_run)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Run Provenance")
      expect(response.body).to include("Agent Run ##{agent_run.id}")
    end

    it "renders provenance as JSON" do
      agent_run = create(:agent_run, project: project, agent_type: "claude_code")

      get provenance_project_agent_run_path(project, agent_run, format: :json)

      expect(response).to have_http_status(:ok)
      payload = JSON.parse(response.body)
      expect(payload.fetch("run")).to include(
        "id" => agent_run.id,
        "agent_type" => "claude_code"
      )
      expect(payload).to include("prompt", "model", "tools", "code_changes", "timeline", "costs", "runner_attempts")
    end
  end

  describe "POST /projects/:project_id/agent_runs" do
    # @spec RUNNER-FALLBACK-016
    it "allows a manual run to opt out of runner fallback" do
      sign_in user
      issue = create(:issue, project: project)

      post project_agent_runs_path(project), params: { issue_id: issue.id, selected_runner_only: "1" }

      expect(response).to have_http_status(:redirect)
      expect(AgentRun.last).to be_selected_runner_only
      expect(AgentRun.last.runner).to be_present
    end

    context "when not authenticated" do
      it "redirects to the sign in page" do
        post project_agent_runs_path(project), params: { issue_id: 1 }
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      let(:issue) { create(:issue, project: project, github_number: 42, title: "Fix the bug") }

      before do
        sign_in user
      end

      it "creates a queued run and redirects with success message" do
        post project_agent_runs_path(project), params: { issue_id: issue.id }
        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("Agent run")
      end

      it "creates an agent run with correct parameters" do
        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id, agent_type: "claude_code" }
        }.to change(AgentRun, :count).by(1)

        agent_run = AgentRun.last
        expect(agent_run.project).to eq(project)
        expect(agent_run.issue).to eq(issue)
        expect(agent_run.initiating_user).to eq(user)
        expect(agent_run.agent_type).to eq("claude_code")
        expect(agent_run.goal).to eq("create_pr")
        expect(agent_run.status).to eq("queued")
      end

      # @spec LAYERED-VERIFY-010 @spec LAYERED-VERIFY-012
      it "rejects layered-verification goals through the generic manual endpoint" do
        %w[layered_verification_audit layered_verification_repair].each do |goal|
          expect {
            post project_agent_runs_path(project), params: {
              goal: goal,
              custom_prompt: "Audit payment authorization."
            }
          }.not_to change(AgentRun, :count)

          expect(response).to redirect_to(new_project_agent_run_path(project, goal: goal))
          expect(flash[:alert]).to include("dedicated entry point")
        end
      end

      it "attaches selected marketplace entries to the queued run" do
        entry = create_prompt_append_marketplace_entry(name: "Repo skill", content: "Use the repo coding workflow.")

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id, marketplace_entry_ids: [ entry.id ] }
        }.to change(AgentRunMarketplaceEntry, :count).by(1)

        attachment = AgentRunMarketplaceEntry.last
        expect(attachment.marketplace_entry).to eq(entry)
        expect(attachment.attachment_source).to eq("manual")
      end

      it "logs and continues when optional marketplace attachment lookup fails" do
        allow(Rails.logger).to receive(:warn)
        allow(MarketplaceEntries::AttachToRun).to receive(:call).and_raise(ActiveRecord::RecordNotFound, "missing entry")

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id }
        }.to change(AgentRun, :count).by(1)

        expect(response).to redirect_to(project_path(project))
        expect(Rails.logger).to have_received(:warn).with(
          hash_including(
            message: "agent_execution.marketplace_attachment_failed",
            error_class: "ActiveRecord::RecordNotFound",
            error: "missing entry"
          )
        )
      end

      it "rolls back the agent run when optional marketplace attachment resolution raises an unexpected error" do
        allow(MarketplaceEntries::AttachToRun).to receive(:call).and_raise("boom")

        expect {
          expect {
            post project_agent_runs_path(project), params: { issue_id: issue.id }
          }.to raise_error(RuntimeError, "boom")
        }.not_to change(AgentRun, :count)
      end

      it "rolls back the agent run when a selected marketplace attachment fails" do
        allow(MarketplaceEntries::AttachToRun).to receive(:call).and_raise("boom")

        expect {
          expect {
            post project_agent_runs_path(project), params: { issue_id: issue.id, marketplace_entry_ids: [ "123" ] }
          }.to raise_error(RuntimeError, "boom")
        }.not_to change(AgentRun, :count)
      end

      it "applies automatic marketplace entries without treating that as consent for unrelated team-default entries" do
        user.settings.update!(marketplace_auto_attach_enabled: true)
        manual_entry = create_prompt_append_marketplace_entry(name: "Manual skill", content: "Use the manual workflow.")
        automatic_entry = create_prompt_append_marketplace_entry(name: "Automatic skill", content: "Apply the automatic workflow.")
        team_default_entry = create_prompt_append_marketplace_entry(name: "Team default skill", content: "Apply the team default workflow.")
        create(:marketplace_entry_rule, marketplace_entry: automatic_entry, mode: "automatic", conditions: {})
        create(:marketplace_entry_rule, marketplace_entry: team_default_entry, mode: "team_default", conditions: {})

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id, marketplace_entry_ids: [ manual_entry.id ] }
        }.to change(AgentRunMarketplaceEntry, :count).by(2)

        run = AgentRun.last
        expect(run.agent_run_marketplace_entries.order(:position).pluck(:attachment_source)).to eq([ "automatic", "manual" ])
      end

      it "shows all active marketplace entries in the run form" do
        create_prompt_append_marketplace_entry(name: "Repo skill", content: "Use the repo coding workflow.")
        create_runtime_marketplace_entry(name: "Tool plugin", entry_type: "plugin")
        create_runtime_marketplace_entry(name: "Provider preset", entry_type: "provider_config")
        create_runtime_marketplace_entry(name: "Repo MCP", entry_type: "mcp_server")

        get new_project_agent_run_path(project)

        expect(response.body).to include("Repo skill")
        expect(response.body).to include("Tool plugin")
        expect(response.body).to include("Provider preset")
        expect(response.body).to include("Repo MCP")
      end

      it "renders marketplace search and filter controls in the run form" do
        create_runtime_marketplace_entry(name: "Ruby skill", entry_type: "skill", tags: [ "ruby", "backend" ])
        create_runtime_marketplace_entry(name: "MCP helper", entry_type: "mcp_server", tags: [ "ops" ])

        get new_project_agent_run_path(project)

        doc = Nokogiri::HTML(response.body)

        expect(doc.at_css("[data-controller='marketplace-picker']")).to be_present
        expect(doc.at_css("input#marketplace-entry-query")).to be_present
        expect(doc.at_css("select#marketplace-entry-type option[value='skill']")).to be_present
        expect(doc.at_css("select#marketplace-entry-type option[value='mcp_server']")).to be_present
        expect(doc.at_css("select#marketplace-entry-tag option[value='ruby']")).to be_present
        expect(doc.at_css("select#marketplace-entry-tag option[value='ops']")).to be_present
        expect(doc.css("[data-marketplace-picker-target='group']").size).to eq(2)
      end

      it "does not show active marketplace entries without a current version" do
        create(:marketplace_entry, account: account, name: "Unversioned entry")

        get new_project_agent_run_path(project)

        expect(response.body).not_to include("Unversioned entry")
      end

      it "applies team-default marketplace entries for an opted-in project member" do
        user.settings.update!(marketplace_auto_attach_enabled: true)
        team_default_entry = create_prompt_append_marketplace_entry(name: "Team default skill", content: "Apply the team default workflow.")
        create(:marketplace_entry_rule, marketplace_entry: team_default_entry, mode: "team_default", conditions: {})

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id }
        }.to change(AgentRunMarketplaceEntry, :count).by(1)

        attachment = AgentRunMarketplaceEntry.last
        expect(attachment.marketplace_entry).to eq(team_default_entry)
        expect(attachment.attachment_source).to eq("team_default")
      end

      it "applies automatic marketplace entries for an opted-in project member" do
        owner = create(:user, :with_default_runner, account: account)
        owner_token = create(:github_token, account: account, created_by: owner)
        shared_project = create(:project, account: account, github_token: owner_token, created_by: owner)
        issue = create(:issue, project: shared_project, github_number: 43, title: "Fix the bug")
        create(:project_membership, project: shared_project, user: user, role: "member")
        user.settings.update!(marketplace_auto_attach_enabled: true)

        automatic_entry = create_prompt_append_marketplace_entry(name: "Automatic skill", content: "Apply the automatic workflow.")
        create(:marketplace_entry_rule, marketplace_entry: automatic_entry, mode: "automatic", conditions: {})

        expect {
          post project_agent_runs_path(shared_project), params: { issue_id: issue.id }
        }.to change(AgentRunMarketplaceEntry, :count).by(1)

        attachment = AgentRunMarketplaceEntry.last
        expect(attachment.marketplace_entry).to eq(automatic_entry)
        expect(attachment.attachment_source).to eq("automatic")
      end

      it "applies automatic and team-default marketplace entries when the account requires them" do
        tenant_setting = account.tenant_setting!
        tenant_setting.update!(
          agent_settings: tenant_setting.agent_settings.merge("marketplace_auto_attach_required" => true)
        )
        automatic_entry = create_prompt_append_marketplace_entry(name: "Automatic skill", content: "Apply the automatic workflow.")
        team_default_entry = create_prompt_append_marketplace_entry(name: "Team default skill", content: "Apply the team default workflow.")
        create(:marketplace_entry_rule, marketplace_entry: automatic_entry, mode: "automatic", conditions: {})
        create(:marketplace_entry_rule, marketplace_entry: team_default_entry, mode: "team_default", conditions: {})

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id }
        }.to change(AgentRunMarketplaceEntry, :count).by(2)

        attachments = AgentRun.last.agent_run_marketplace_entries.order(:position)
        expect(attachments.pluck(:marketplace_entry_id)).to eq([ automatic_entry.id, team_default_entry.id ])
        expect(attachments.pluck(:attachment_source)).to eq([ "automatic", "team_default" ])
      end

      it "enqueues ProcessRunQueueJob" do
        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id }
        }.to have_enqueued_job(ProcessRunQueueJob)
      end

      def create_prompt_append_marketplace_entry(name:, content:)
        entry = create(:marketplace_entry, account: account, name:)
        version = create(:marketplace_entry_version,
          marketplace_entry: entry,
          canonical_artifact: {
            "attachment_strategy" => "prompt_append",
            "content" => content
          })
        entry.update!(current_version: version)
        entry
      end

      def create_runtime_marketplace_entry(name:, entry_type:, tags: [ "team" ])
        entry = create(:marketplace_entry, account: account, name:, entry_type:, tags:)
        version = create(:marketplace_entry_version, marketplace_entry: entry)
        entry.update!(current_version: version)
        entry
      end

      it "persists the selected priority tier and syncs the issue label" do
        github_client = instance_double(GithubClient, remove_label_from_issue: true, add_labels_to_issue: true)
        allow(GithubClient).to receive(:new).and_return(github_client)
        issue.update!(labels: [ "bug", "P3" ])

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id, priority_tier: "P1" }
        }.to change(AgentRun, :count).by(1)

        expect(AgentRun.last.priority_tier).to eq("P1")
        expect(issue.reload.labels).to contain_exactly("bug", "P1")
        expect(github_client).to have_received(:remove_label_from_issue).with(project.full_name, issue.github_number, "P3")
        expect(github_client).to have_received(:add_labels_to_issue).with(project.full_name, issue.github_number, [ "P1" ])
      end

      it "rolls back the agent run when the local issue label update fails" do
        expect(GithubClient).not_to receive(:new)
        issue.update_column(:paid_state, "bogus")

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id, priority_tier: "P1" }
        }.not_to change(AgentRun, :count)

        expect(issue.reload.labels).to be_blank
        expect(response).to redirect_to(new_project_agent_run_path(project, goal: "create_pr"))
      end

      it "redirects with error when no issue selected" do
        post project_agent_runs_path(project)
        expect(response).to redirect_to(new_project_agent_run_path(project, goal: "create_pr"))
        follow_redirect!
        expect(response.body).to include("Please select an issue")
      end

      it "creates a lid_planning run from plan_docs alone with no issue or prompt" do
        expect {
          post project_agent_runs_path(project), params: {
            goal: "lid_planning",
            plan_docs: [ { "name" => "docs/rdrs/RDR-051.md" } ]
          }
        }.to change(AgentRun, :count).by(1)

        agent_run = AgentRun.last
        expect(agent_run.goal).to eq("lid_planning")
        expect(agent_run.issue_id).to be_nil
        expect(agent_run.custom_prompt).to be_nil
        expect(agent_run.external_metadata["plan_docs"]).to eq(
          [ { "name" => "docs/rdrs/RDR-051.md" } ]
        )
        expect(response).to redirect_to(project_path(project))
      end

      it "redirects with error when lid_planning has no plan_docs, issue, or prompt" do
        post project_agent_runs_path(project), params: { goal: "lid_planning" }

        expect(response).to redirect_to(new_project_agent_run_path(project, goal: "lid_planning"))
        follow_redirect!
        expect(response.body).to include("Please select an issue")
      end

      it "rejects a create_pr run when the issue already has an open paid-generated PR" do
        pr_issue = create(:issue, project: project, github_number: 42, title: "Has paid PR")
        pr = create(:issue, :pull_request, project: project, github_number: 99,
          github_state: "open", parent_issue: pr_issue)
        create(:agent_run, :completed, project: project, issue: pr_issue,
          pull_request_number: pr.github_number,
          pull_request_url: pr.github_url)

        expect {
          post project_agent_runs_path(project),
            params: { goal: "create_pr", issue_id: pr_issue.id }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(new_project_agent_run_path(project, goal: "create_pr"))
        follow_redirect!
        expect(response.body).to include("Paid already opened PR ##{pr.github_number}")
      end

      context "with pull_request_id parameter" do
        let(:pr) { create(:issue, :pull_request, project: project, github_number: 77, title: "Fix styles") }

        it "creates a queued run with source_pull_request_number from dropdown" do
          expect {
            post project_agent_runs_path(project), params: { pull_request_id: pr.id }
          }.to change(AgentRun, :count).by(1)

          agent_run = AgentRun.last
          expect(agent_run.source_pull_request_number).to eq(77)
          expect(agent_run.status).to eq("queued")
          expect(response).to redirect_to(project_path(project))
        end

        it "enqueues ProcessRunQueueJob for PR runs" do
          expect {
            post project_agent_runs_path(project), params: { pull_request_id: pr.id }
          }.to have_enqueued_job(ProcessRunQueueJob)
        end
      end

      context "when at capacity" do
        before do
          allow(Capacity::RunAdmission).to receive(:call).and_return({ allowed: false })
        end

        it "creates a queued agent run" do
          expect {
            post project_agent_runs_path(project), params: { issue_id: issue.id }
          }.to change(AgentRun, :count).by(1)

          expect(AgentRun.last.status).to eq("queued")
          expect(AgentRun.last.issue).to eq(issue)
        end

        it "redirects with queued notice" do
          post project_agent_runs_path(project), params: { issue_id: issue.id }

          expect(response).to redirect_to(project_path(project))
          follow_redirect!
          expect(response.body).to include("queued")
        end

        it "queues runs with custom prompt" do
          post project_agent_runs_path(project), params: {
            custom_prompt: "Fix the bug"
          }

          expect(AgentRun.last.status).to eq("queued")
          expect(AgentRun.last.custom_prompt).to eq("Fix the bug")
        end

        it "rejects duplicate queued run for the same issue via DB constraint" do
          create(:agent_run, :queued, project: project, issue: issue)

          post project_agent_runs_path(project), params: { issue_id: issue.id }

          expect(response).to redirect_to(new_project_agent_run_path(project, goal: "create_pr"))
          follow_redirect!
          expect(response.body).to include("already queued or in progress")
        end
      end

      it "queues the run instead of crashing when auto mode has no tenant setting row yet" do
        user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil)
        allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
          available: true,
          effective_agent_budget_bytes: user.settings.container_memory_bytes,
          snapshot_at: Time.current,
          confidence: "high",
          docker_memory_bytes: user.settings.container_memory_bytes
        )
        create(:agent_run, :running, project: project)

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id }
        }.to change(AgentRun, :count).by(1)

        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("queued")
      end

      # @spec RUNNER-FALLBACK-027
      it "defers an inherited runner assignment until dispatch" do
        post project_agent_runs_path(project), params: { issue_id: issue.id }

        expect(AgentRun.last.agent_type).to eq("claude_code")
        expect(AgentRun.last.runner).to be_nil
      end

      it "ignores invalid agent types and defaults to configured runner" do
        post project_agent_runs_path(project), params: { issue_id: issue.id, agent_type: "invalid" }

        expect(AgentRun.last.agent_type).to eq("claude_code")
      end

      it "falls back when a managed runner is requested but not enabled for the user" do
        post project_agent_runs_path(project), params: { issue_id: issue.id, agent_type: "cursor" }

        expect(AgentRun.last.agent_type).to eq("claude_code")
      end

      it "uses the project owner's runner selection when the signed-in user is not the owner" do
        owner = project.created_by
        owner_cursor = owner.runners.create!(
          runner_key: "cursor",
          auth_type: "subscription",
          enabled_for_agent_runs: true,
          enabled_for_fallback: true
        )
        owner.settings.update!(default_agent_runner: owner_cursor.routing_key)

        post project_agent_runs_path(project), params: { issue_id: issue.id }

        expect(AgentRun.last.runner).to be_nil
        expect(AgentRun.last.agent_type).to eq("cursor")
      end

      it "rejects explicitly selecting a host that is not placement-ready" do
        create(:docker_host, :local, account: project.account,
          identifier: "failing-host", display_name: "Failing Host",
          readiness_status: "failing", image_status: "ready", required_network_status: "ready")

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id, container_host: "failing-host" }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(new_project_agent_run_path(project, goal: "create_pr"))
        expect(flash[:alert]).to eq("Please choose a healthy compatible Docker host.")
      end

      it "falls back to the first healthy compatible host when the preferred host is not placement-ready" do
        create(:runner_credential, account: project.account, created_by: project.created_by, runner_key: "claude",
          token: "sk-ant-oat01-managed-placement")
        create(:docker_host, :local, account: project.account,
          identifier: "preferred-host", display_name: "Preferred Host",
          fallback_eligible: true, readiness_status: "failing", image_status: "ready", required_network_status: "ready")
        create(:docker_host, :local, account: project.account,
          identifier: "healthy-host", display_name: "Healthy Host",
          fallback_eligible: true, readiness_status: "ready", image_status: "ready", required_network_status: "ready")

        project.account.tenant_setting!.update!(
          preferred_docker_host_identifier: "preferred-host",
          docker_host_fallback_behavior: "first_healthy"
        )

        post project_agent_runs_path(project), params: { issue_id: issue.id }

        expect(response).to redirect_to(project_path(project))
        expect(AgentRun.last.container_host).to be_nil
      end

      # @spec CONTAINER-RUNTIME-073
      it "checks the selected remote host when local project slots are full" do
        create_placement_ready_remote_host(project: project, identifier: "remote-host")
        configure_codex_create_pr_default!(project)
        project.created_by.settings.update!(max_parallel_agents_per_project: 1)
        create(:agent_run, :running, project: project, container_host: "local")

        post project_agent_runs_path(project), params: { issue_id: issue.id, container_host: "remote-host" }

        expect(response).to redirect_to(project_path(project))
        expect(flash[:notice]).to include("will start momentarily")
      end

      it "allows explicit remote host selection for Codex with managed auth" do
        create_placement_ready_remote_host(project: project, identifier: "remote-host")
        configure_codex_create_pr_default!(project)

        post project_agent_runs_path(project), params: { issue_id: issue.id, container_host: "remote-host" }

        expect(response).to redirect_to(project_path(project))
        expect(AgentRun.last).to have_attributes(runner: nil, agent_type: "codex", container_host: nil)
        expect(AgentRun.last.external_metadata).to include(
          "container_host_selection" => include("explicit_host" => "remote-host")
        )
      end

      # @spec CONTAINER-RUNTIME-030
      it "allows explicit remote host selection when Codex only needs the restricted network" do
        create_placement_ready_remote_host(project: project, identifier: "proxy-ready-host",
          required_infra_network_status: "unknown")
        configure_codex_create_pr_default!(project, auth_type: "api_key")

        post project_agent_runs_path(project), params: { issue_id: issue.id, container_host: "proxy-ready-host" }

        expect(response).to redirect_to(project_path(project))
        expect(AgentRun.last).to have_attributes(runner: nil, agent_type: "codex", container_host: nil)
        expect(AgentRun.last.container_host_selection).to include("explicit_host" => "proxy-ready-host")
      end

      it "keeps a preferred remote host eligible for Codex with managed auth" do
        create_placement_ready_remote_host(project: project, identifier: "preferred-host")
        configure_codex_create_pr_default!(project)
        project.account.tenant_setting!.update!(
          preferred_docker_host_identifier: "preferred-host",
          docker_host_fallback_behavior: "first_healthy"
        )

        post project_agent_runs_path(project), params: { issue_id: issue.id }

        expect(response).to redirect_to(project_path(project))
        expect(AgentRun.last).to have_attributes(runner: nil, agent_type: "codex", container_host: nil)
        expect(AgentRun.last.external_metadata).not_to have_key("container_host_selection")
      end

      # @spec CONTAINER-RUNTIME-002
      it "defers host assignment to the queue for capacity-aware placement" do
        create_placement_ready_remote_host(project: project, identifier: "preferred-host")
        configure_codex_create_pr_default!(project)
        project.account.tenant_setting!.update!(
          preferred_docker_host_identifier: "preferred-host",
          docker_host_fallback_behavior: "capacity_aware"
        )

        post project_agent_runs_path(project), params: { issue_id: issue.id }

        expect(response).to redirect_to(project_path(project))
        expect(AgentRun.last.container_host).to be_nil
        expect(AgentRun.last.external_metadata).not_to have_key("container_host_selection")
      end

      # @spec RUNNER-PROVISIONING-002
      it "rejects the run with runner setup guidance when the owner has no enabled runner" do
        default_runner.update!(enabled_for_agent_runs: false)

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id }
        }.not_to change { [ AgentRun.count, Runner.count, RunnerCredential.count ] }

        expect(response).to redirect_to(new_project_agent_run_path(project, goal: "create_pr"))
        follow_redirect!
        expect(response.body).to include("Add or enable a runner to start agent runs.")
        setup_link = Nokogiri::HTML(response.body).at_xpath("//a[normalize-space()='Set up a runner']")
        expect(setup_link&.[]("href")).to eq(runners_path)
      end

      context "when budget blocks run creation" do
        let(:issue) { create(:issue, project: project, github_number: 42, title: "Fix the bug") }

        before do
          create(:cost_budget, :hard_stop, :daily, project: project,
            limit_cents: 100, current_usage_cents: 200,
            period_started_at: Time.current.beginning_of_day)
        end

        it "does not create an agent run" do
          expect {
            post project_agent_runs_path(project), params: { issue_id: issue.id }
          }.not_to change(AgentRun, :count)
        end

        it "redirects with a user-friendly budget alert" do
          post project_agent_runs_path(project), params: { issue_id: issue.id }

          expect(response).to redirect_to(new_project_agent_run_path(project, goal: "create_pr"))
          expect(flash[:alert]).to include("budget has been reached")
        end
      end

      # @spec ISSUE-ENHANCEMENT-011 @spec OPERATOR-INBOX-002D
      it "moves a manual_review issue out of the lane when queued through the bulk enhance form" do
        parked = create(:issue, project: project, github_number: 91, paid_state: "manual_review",
          manual_review_reason: "Round limit reached.")

        post project_agent_runs_path(project), params: { goal: "enhance_issue", issue_ids: [ parked.id ] }

        expect(response).to redirect_to(project_path(project))
        parked.reload
        expect(parked.paid_state).to eq("in_progress")
        expect(parked.manual_review_started_at).to be_nil
        expect(parked.manual_review_reason).to be_nil
      end

      # @spec MODEL-SELECTION-006
      it "rejects an unknown manual model request before queueing" do
        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id, requested_model: "GPT-5.4" }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(new_project_agent_run_path(project, goal: "create_pr"))
        expect(flash[:alert]).to eq("Unknown model request 'GPT-5.4'")
      end

      # @spec MODEL-SELECTION-006
      it "rejects a project-excluded manual model request" do
        model = create(:llm_model)
        project.update!(model_preferences: { "excluded_model_ids" => [ model.model_id ] })

        expect {
          post project_agent_runs_path(project), params: { issue_id: issue.id, requested_model: model.model_id }
        }.not_to change(AgentRun, :count)
        expect(flash[:alert]).to eq("Model '#{model.model_id}' is excluded by project policy")
      end

      # @spec MODEL-SELECTION-006
      it "keeps the original target after a dated alias changes" do
        model = create(:llm_model, :openai)
        create(:llm_model_alias, alias_name: "latest", llm_model: model, effective_from: 1.day.ago, effective_to: 1.hour.from_now)
        post project_agent_runs_path(project), params: { issue_id: issue.id, requested_model: "latest" }
        run = project.agent_runs.last
        create(:llm_model_alias, alias_name: "latest", llm_model: create(:llm_model, :openai, model_id: "gpt-astra"),
          effective_from: 1.hour.from_now)
        travel 2.hours do
          expect(run.reload.requested_model).to eq(model.model_id)
          expect(Models::RequestPolicy.catalog_model(run.requested_model)).to eq(model)
        end
      end

      # @spec MODEL-SELECTION-006
      it "persists a valid explicit manual model request" do
        model = create(:llm_model, model_id: "claude-fable-5")
        post project_agent_runs_path(project), params: { issue_id: issue.id, requested_model: "  #{model.model_id}  " }

        expect(project.agent_runs.last).to have_attributes(requested_model: model.model_id, requested_model_source: "explicit")
      end

      it "rejects an unsupported goal" do
        expect {
          post project_agent_runs_path(project), params: { goal: "invalid", issue_id: issue.id }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(new_project_agent_run_path(project, goal: "invalid"))
        expect(flash[:alert]).to include("Unsupported agent run goal")
      end

      context "with goal=review" do
        let(:pr) { create(:issue, :pull_request, project: project, github_number: 55, title: "Review target PR") }

        it "uses the goal-specific default runner when no runner is selected" do
          owner = project.created_by
          codex = owner.runners.create!(
            runner_key: "codex",
            auth_type: "subscription",
            enabled_for_agent_runs: true,
            enabled_for_fallback: true
          )
          owner.settings.update!(default_agent_runners_by_goal: { "review" => codex.routing_key })

          post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ pr.id ] }

          expect(AgentRun.last.runner).to be_nil
          expect(AgentRun.last.agent_type).to eq("codex")
        end

        it "creates a review agent run with source_pull_request_number" do
          expect {
            post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ pr.id ] }
          }.to change(AgentRun, :count).by(1)

          agent_run = AgentRun.last
          expect(agent_run.goal).to eq("review")
          expect(agent_run.source_pull_request_number).to eq(55)
          expect(agent_run.status).to eq("queued")
          expect(response).to redirect_to(project_path(project))
        end

        it "snapshots the project's effective review depth preset onto the run" do # @spec REVIEW-DEPTH-006
          allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
          project.update!(review_settings: {
            "enabled" => true,
            "methods" => { "paid_agent" => { "enabled" => true, "review_depth" => "focused" } }
          })

          post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ pr.id ] }

          expect(AgentRun.last.review_depth_snapshot).to eq("focused")
        end

        it "snapshots the balanced default onto review runs for unconfigured projects" do # @spec REVIEW-DEPTH-006
          post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ pr.id ] }

          expect(AgentRun.last.review_depth_snapshot).to eq("balanced")
        end

        it "redirects with error when no pull request selected" do
          post project_agent_runs_path(project), params: { goal: "review" }

          expect(response).to redirect_to(new_project_agent_run_path(project, goal: "review"))
          follow_redirect!
          expect(response.body).to include("Please select at least one pull request to review")
        end

        it "enqueues ProcessRunQueueJob for review runs" do
          expect {
            post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ pr.id ] }
          }.to have_enqueued_job(ProcessRunQueueJob)
        end

        it "creates one agent run per selected PR when multiple are selected" do
          pr2 = create(:issue, :pull_request, project: project, github_number: 56, title: "Second PR")

          expect {
            post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ pr.id, pr2.id ] }
          }.to change(AgentRun, :count).by(2)

          pr_numbers = AgentRun.last(2).map(&:source_pull_request_number)
          expect(pr_numbers).to contain_exactly(55, 56)
          expect(response).to redirect_to(project_path(project))
          expect(flash[:notice]).to include("2 agent runs queued")
        end

        it "redirects with error when all PR IDs are invalid" do
          post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ 999_999_999 ] }

          expect(response).to redirect_to(new_project_agent_run_path(project, goal: "review"))
          expect(flash[:alert]).to include("None of the selected pull requests could be found")
        end

        it "redirects with error when pull_request_ids param is an empty array" do
          post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [] }

          expect(response).to redirect_to(new_project_agent_run_path(project, goal: "review"))
          expect(flash[:alert]).to include("Please select at least one pull request to review.")
        end

        it "rejects negative and zero PR IDs" do
          post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ "-1", "0" ] }

          expect(response).to redirect_to(new_project_agent_run_path(project, goal: "review"))
          expect(flash[:alert]).to include("Please select at least one pull request to review.")
        end

        it "filters out non-numeric PR IDs" do
          post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ "abc", "", pr.id.to_s ] }

          expect(AgentRun.count).to eq(1)
          expect(AgentRun.last.source_pull_request_number).to eq(55)
        end

        it "filters out PRs with active runs server-side and creates runs for the rest" do
          pr2 = create(:issue, :pull_request, project: project, github_number: 56, title: "Second PR")
          create(:agent_run, :queued, project: project, issue: nil,
            source_pull_request_number: pr.github_number, goal: "review")

          expect {
            post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ pr.id, pr2.id ] }
          }.to change(AgentRun, :count).by(1)

          expect(AgentRun.last.source_pull_request_number).to eq(56)
          expect(response).to redirect_to(project_path(project))
        end

        it "redirects with error when all selected PRs have active runs" do
          create(:agent_run, :queued, project: project, issue: nil,
            source_pull_request_number: pr.github_number, goal: "review")

          expect {
            post project_agent_runs_path(project), params: { goal: "review", pull_request_ids: [ pr.id ] }
          }.not_to change(AgentRun, :count)

          expect(response).to redirect_to(new_project_agent_run_path(project, goal: "review"))
          expect(flash[:alert]).to include("already have active runs")
        end
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/quick_create" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        post quick_create_project_agent_runs_path(project), params: { issue_id: 1 }
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      let(:issue) { create(:issue, project: project, github_number: 42, title: "Fix the bug") }

      before { sign_in user }

      # @spec MODEL-SELECTION-006
      it "rejects an inactive model on quick creation" do
        model = create(:llm_model, :inactive)
        expect {
          post quick_create_project_agent_runs_path(project), params: { issue_id: issue.id, requested_model: model.model_id }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_path(project))
        expect(flash[:alert]).to eq("Model '#{model.model_id}' is inactive")
      end

      it "creates a queued run with configured defaults and redirects" do
        expect {
          post quick_create_project_agent_runs_path(project), params: { issue_id: issue.id }
        }.to change(AgentRun, :count).by(1)

        agent_run = AgentRun.last
        expect(agent_run.project).to eq(project)
        expect(agent_run.issue).to eq(issue)
        expect(agent_run.initiating_user).to eq(user)
        expect(agent_run.agent_type).to eq("claude_code")
        expect(agent_run.goal).to eq("create_pr")
        expect(agent_run.status).to eq("queued")
        expect(agent_run.custom_prompt).to be_nil
        expect(response).to redirect_to(project_path(project))
      end

      it "enqueues ProcessRunQueueJob" do
        expect {
          post quick_create_project_agent_runs_path(project), params: { issue_id: issue.id }
        }.to have_enqueued_job(ProcessRunQueueJob)
      end

      it "redirects with error when no issue or pull request selected" do
        post quick_create_project_agent_runs_path(project)
        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("Please select an issue or pull request")
      end

      context "with pull_request_id parameter" do
        let(:pr) { create(:issue, :pull_request, project: project, github_number: 77, title: "Fix styles") }

        it "creates a queued run with source_pull_request_number" do
          expect {
            post quick_create_project_agent_runs_path(project), params: { pull_request_id: pr.id }
          }.to change(AgentRun, :count).by(1)

          agent_run = AgentRun.last
          expect(agent_run.source_pull_request_number).to eq(77)
          expect(agent_run.agent_type).to eq("claude_code")
          expect(agent_run.goal).to eq("create_pr")
          expect(agent_run.status).to eq("queued")
          expect(response).to redirect_to(project_path(project))
        end
      end

      it "rejects quick run for an issue with an open paid-generated pull request" do
        pr_issue = create(:issue, project: project, github_number: 42, title: "Fix the bug")
        pr = create(:issue, :pull_request, project: project, github_number: 99,
          github_state: "open", parent_issue: pr_issue)
        create(:agent_run, :completed, project: project, issue: pr_issue,
          pull_request_number: pr.github_number,
          pull_request_url: pr.github_url)

        expect {
          post quick_create_project_agent_runs_path(project), params: { issue_id: pr_issue.id }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("Paid already opened PR ##{pr.github_number}")
      end

      it "allows quick run when the associated pull request was not paid-generated" do
        pr_issue = create(:issue, project: project, github_number: 42, title: "Fix the bug")
        create(:issue, :pull_request, project: project, github_number: 100,
          github_state: "open", parent_issue: pr_issue)

        expect {
          post quick_create_project_agent_runs_path(project), params: { issue_id: pr_issue.id }
        }.to change(AgentRun, :count).by(1)
      end

      it "re-enables quick run once the paid-generated pull request is closed" do
        pr_issue = create(:issue, project: project, github_number: 42, title: "Fix the bug")
        pr = create(:issue, :pull_request, :closed, project: project, github_number: 99,
          parent_issue: pr_issue)
        create(:agent_run, :completed, project: project, issue: pr_issue,
          pull_request_number: pr.github_number,
          pull_request_url: pr.github_url)

        expect {
          post quick_create_project_agent_runs_path(project), params: { issue_id: pr_issue.id }
        }.to change(AgentRun, :count).by(1)
      end

      it "ignores goal params and still uses quick-run defaults" do
        expect {
          post quick_create_project_agent_runs_path(project), params: {
            issue_id: issue.id,
            agent_type: "different_agent",
            goal: "different_goal"
          }
        }.to change(AgentRun, :count).by(1)

        agent_run = AgentRun.last
        expect(agent_run.project).to eq(project)
        expect(agent_run.issue).to eq(issue)
        expect(agent_run.agent_type).to eq("claude_code")
        expect(agent_run.goal).to eq("create_pr")
        expect(agent_run.status).to eq("queued")
      end

      it "handles duplicate queued run via DB constraint" do
        create(:agent_run, :queued, project: project, issue: issue)

        post quick_create_project_agent_runs_path(project), params: { issue_id: issue.id }

        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("already queued or in progress")
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/bootstrap_readiness" do
    # @spec PROJECT-READINESS-007
    context "when authenticated" do
      before do
        sign_in user
        project.update!(tdd_mode: "strict", readiness_gaps: [
          { "kind" => "missing_ci", "description" => "CI is required.", "evidence" => {} }
        ])
      end

      it "queues one explicit bootstrap run with the readiness evidence" do
        expect {
          post bootstrap_readiness_project_agent_runs_path(project)
        }.to change(AgentRun, :count).by(1)

        run = AgentRun.last
        expect(run).to have_attributes(goal: "bootstrap_readiness", trigger_type: "manual", status: "queued")
        expect(run.custom_prompt).to include("CI is required.")
        expect(response).to redirect_to(project_agent_run_path(project, run))
      end

      it "refuses a direct bootstrap request when repository-profile evidence is unavailable" do # @spec PROJECT-READINESS-007 PROJECT-READINESS-014
        project.update!(readiness_gaps: [
          { "kind" => "repository_profile_unavailable", "description" => "Repository profile detection is unavailable.", "evidence" => {} }
        ])
        allow(ProcessRunQueueJob).to receive(:perform_later).and_call_original

        expect {
          post bootstrap_readiness_project_agent_runs_path(project)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(inbox_path)
        expect(flash[:alert]).to include("Repository profile detection is unavailable")
        expect(ProcessRunQueueJob).not_to have_received(:perform_later)
      end

      it "does not queue a second unfinished bootstrap attempt" do
        create(:agent_run, project: project, goal: "bootstrap_readiness", status: "running")

        expect {
          post bootstrap_readiness_project_agent_runs_path(project)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(inbox_path)
      end

      it "allows a new explicit attempt after failure" do
        create(:agent_run, :failed, project: project, goal: "bootstrap_readiness")

        expect {
          post bootstrap_readiness_project_agent_runs_path(project)
        }.to change(AgentRun, :count).by(1)
      end

      # @spec RUNNER-PROVISIONING-002
      it "rejects bootstrap with runner setup guidance when the owner has no enabled runner" do
        default_runner.update!(enabled_for_agent_runs: false)

        expect {
          post bootstrap_readiness_project_agent_runs_path(project)
        }.not_to change { [ AgentRun.count, Runner.count ] }

        expect(response).to redirect_to(inbox_path)
        expect(flash[:alert]).to include("Add or enable a runner to start agent runs.")
        expect(flash[:runner_setup_required]).to be(true)
      end

      it "does not use the generic manual retry path after failure" do
        failed_run = create(:agent_run, :failed, project: project, goal: "bootstrap_readiness")

        expect {
          post retry_project_agent_run_path(project, failed_run)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(inbox_path)
      end

      # @spec LAYERED-VERIFY-011 @spec LAYERED-VERIFY-013 @spec LAYERED-VERIFY-020
      it "resumes an interrupted layered-verification run through revalidation instead of a blind retry" do
        obligation = create(:layered_verification_obligation, project: project)
        obligation.record_approval!(revision: "intent-v1", approval_reference: "docs/intent/payments.md", persisted: true)
        metadata = { "layered_verification" => {
          "obligation_ids" => [ obligation.id ], "target_revision" => "sha-1", "budget" => { "max_minutes" => 5 },
          "dependencies" => { "environment" => "isolated_execution_environment" },
          "plan" => { obligation.id.to_s => { "selected_checks" => %w[formal_verification] } }
        } }
        now = Time.current
        audit = create(:agent_run, :failed, issue: nil, project: project, goal: "layered_verification_audit",
          base_commit_sha: "sha-1", external_metadata: metadata, started_at: now - 2.minutes, completed_at: now)
        allow(FeatureFlags).to receive(:enabled?).and_call_original
        allow(FeatureFlags).to receive(:enabled?).with(:layered_verification_add_on, project: project).and_return(true)

        expect {
          post retry_project_agent_run_path(project, audit)
        }.to change(AgentRun, :count).by(1)

        successor = AgentRun.last.tap { expect(audit.reload.status).to eq("retried") }
        expect(successor).to have_attributes(goal: "layered_verification_audit", status: "queued", base_commit_sha: "sha-1")
        expect(successor.external_metadata.dig("layered_verification", "resumption", "resumed_from_run_id")).to eq(audit.id)
        expect(successor.external_metadata.dig("layered_verification", "impact")).to include("reused_check_result_ids")
        expect(response).to redirect_to(project_agent_run_path(project, successor))
      end

      # @spec LAYERED-VERIFY-020
      it "rejects resuming a completed layered-verification run, which must start from the dedicated entry point" do
        audit = create(:agent_run, project: project, goal: "layered_verification_audit", status: "completed",
          external_metadata: { "layered_verification" => { "obligation_ids" => [], "target_revision" => "sha-1",
            "budget" => { "max_minutes" => 5 } } })
        allow(FeatureFlags).to receive(:enabled?).and_call_original
        allow(FeatureFlags).to receive(:enabled?).with(:layered_verification_add_on, project: project).and_return(true)

        expect {
          post retry_project_agent_run_path(project, audit)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_agent_run_path(project, audit))
        follow_redirect!
        expect(response.body).to include("only interrupted layered-verification runs can resume")
      end

      # @spec LAYERED-VERIFY-020
      it "rejects resuming a layered-verification run whose budget is exhausted" do
        obligation = create(:layered_verification_obligation, project: project)
        obligation.record_approval!(revision: "intent-v1", approval_reference: "docs/intent/payments.md", persisted: true)
        metadata = { "layered_verification" => {
          "obligation_ids" => [ obligation.id ], "target_revision" => "sha-1",
          "budget" => { "max_minutes" => 2 }, "dependencies" => {}
        } }
        now = Time.current
        audit = create(:agent_run, :failed, issue: nil, project: project, goal: "layered_verification_audit",
          external_metadata: metadata, started_at: now - 2.minutes, completed_at: now)
        allow(FeatureFlags).to receive(:enabled?).and_call_original
        allow(FeatureFlags).to receive(:enabled?).with(:layered_verification_add_on, project: project).and_return(true)

        expect {
          post retry_project_agent_run_path(project, audit)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_agent_run_path(project, audit))
        follow_redirect!
        expect(response.body).to include("no budget remains for resumption")
      end

      # @spec LAYERED-VERIFY-012
      it "rejects resuming layered-verification runs while the add-on is disabled" do
        audit = create(:agent_run, :failed, project: project, goal: "layered_verification_audit")

        expect {
          post retry_project_agent_run_path(project, audit)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_agent_run_path(project, audit))
        follow_redirect!
        expect(response.body).to include("layered verification is not enabled")
      end

      # @spec PARTIAL-CLOSEOUT-032
      it "does not use the generic manual retry path for technical-prerequisite validations" do
        validation = create(:agent_run, :failed, project: project,
          goal: "technical_prerequisite_validation", synthetic: true)

        expect {
          post retry_project_agent_run_path(project, validation)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_agent_run_path(project, validation))
        follow_redirect!
        expect(response.body).to include("Technical-prerequisite validations must be started again")
      end

      it "does not queue a bootstrap attempt while a rate-limited attempt recovers" do
        # A rate-limited run remains dedup-blocking while its recovery window
        # is pending, even though it is not in UNFINISHED_STATUSES.
        create(:agent_run, project: project, goal: "bootstrap_readiness", status: "rate_limited")

        expect {
          post bootstrap_readiness_project_agent_runs_path(project)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(inbox_path)
        follow_redirect!
        expect(response.body).to include("A bootstrap attempt is already in progress")
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/bump_priority" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        post bump_priority_project_agent_runs_path(project), params: { pull_request_id: 1 }
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      let(:pr) { create(:issue, :pull_request, project: project, github_number: 77, title: "Fix styles") }

      before { sign_in user }

      it "prioritizes the selected queued retry without converting it to manual" do # @spec QUEUE-TIER-008
        run = create(:agent_run, :queued, :automatic, project: project,
          source_pull_request_number: 77, custom_prompt: "Fix PR")

        post bump_priority_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        run.reload
        expect(run.trigger_type).to eq("automatic")
        expect(run.operator_coding_priority_requested_at).to be_present
        expect(account.account_activity_events.where(action: "agent_run.coding_priority_requested", subject: run)).to exist
        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("Priority requested")
      end

      it "does not prioritize a retained queued retry" do # @spec QUEUE-TIER-008
        run = create(:agent_run, :queued, :automatic, project: project,
          source_pull_request_number: 77, custom_prompt: "Fix PR", container_id: "retained-container")

        post bump_priority_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(run.reload).to have_attributes(container_id: "retained-container", operator_coding_priority_requested_at: nil)
        expect(account.account_activity_events.where(action: "agent_run.coding_priority_requested", subject: run)).not_to exist
        expect(response).to redirect_to(project_path(project))
      end

      it "enqueues ProcessRunQueueJob" do
        create(:agent_run, :queued, :automatic, project: project,
          source_pull_request_number: 77, custom_prompt: "Fix PR")

        expect {
          post bump_priority_project_agent_runs_path(project), params: { pull_request_id: pr.id }
        }.to have_enqueued_job(ProcessRunQueueJob)
      end

      it "prioritizes only one existing retry for the selected pull request" do
        _pr2 = create(:issue, :pull_request, project: project, github_number: 78, title: "Other PR")
        run1 = create(:agent_run, :queued, :automatic, project: project,
          source_pull_request_number: 77, custom_prompt: "Fix PR 1")
        run2 = create(:agent_run, :queued, :automatic, project: project,
          source_pull_request_number: 78, custom_prompt: "Fix PR 2")

        post bump_priority_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(run1.reload.operator_coding_priority_requested_at).to be_present
        expect(run2.reload.trigger_type).to eq("automatic")
        expect(run2.operator_coding_priority_requested_at).to be_nil
      end

      it "prioritizes a coding retry when an older review run exists for the pull request" do # @spec QUEUE-TIER-008
        review_run = create(:agent_run, :queued, :automatic, project: project, goal: "review",
          source_pull_request_number: 77, created_at: 2.minutes.ago)
        coding_retry = create(:agent_run, :queued, :automatic, project: project, goal: "create_pr",
          source_pull_request_number: 77, created_at: 1.minute.ago)

        post bump_priority_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(review_run.reload.operator_coding_priority_requested_at).to be_nil
        expect(coding_retry.reload.operator_coding_priority_requested_at).to be_present
        expect(response).to redirect_to(project_path(project))
      end

      it "redirects with error when no pull request selected" do
        post bump_priority_project_agent_runs_path(project)
        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("Please select a pull request")
      end

      it "redirects with error when pull_request_id is invalid" do
        post bump_priority_project_agent_runs_path(project), params: { pull_request_id: 999_999 }
        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("Please select a pull request")
      end

      it "redirects with error when no queued auto-continue runs exist" do
        create(:agent_run, :completed, :automatic, project: project,
          source_pull_request_number: 77, custom_prompt: "Fix PR")

        post bump_priority_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("No queued auto-continue runs")
      end

      it "does not affect manual runs" do
        manual_run = create(:agent_run, :queued, :manual, project: project,
          source_pull_request_number: 77, custom_prompt: "Manual fix")

        post bump_priority_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(manual_run.reload.trigger_type).to eq("manual")
        expect(response).to redirect_to(project_path(project))
        follow_redirect!
        expect(response.body).to include("No queued auto-continue runs")
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/prioritize_first_implementation" do
    let(:issue) { create(:issue, project:, github_state: "open") }
    let(:run) do
      create(:agent_run, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: true,
        initiating_user: user, execution_origin: "paid_native")
    end

    before { sign_in user }

    it "does not record priority without explicit confirmation" do # @spec QUEUE-TIER-010
      post prioritize_first_implementation_project_agent_runs_path(project), params: { agent_run_id: run.id }

      expect(run.reload.operator_coding_priority_requested_at).to be_nil
      expect(account.account_activity_events.where(action: "agent_run.first_implementation_priority_requested")).not_to exist
      expect(response).to redirect_to(project_path(project))
    end

    it "records priority after explicit confirmation" do # @spec QUEUE-TIER-010
      post prioritize_first_implementation_project_agent_runs_path(project),
        params: { agent_run_id: run.id, confirmed: true }

      expect(run.reload.operator_coding_priority_requested_at).to be_present
      expect(response).to redirect_to(project_agent_run_path(project, run))
    end
  end

  describe "POST /projects/:project_id/agent_runs/unblock_escalation" do
    let(:escalated_pr) do
      create(:issue, :pull_request,
        project: project,
        github_number: 88,
        title: "Fix flaky specs",
        pr_review_phase: "escalated",
        pr_escalation_reason: Issue::PR_ESCALATION_REASON_FAILURE_STREAK,
        labels: [ "paid-generated", "paid-automation", "paid-escalated" ],
        draft_review_count: 12,
        pr_followup_count: 4)
    end

    context "when not authenticated" do
      # @spec PR-ESCALATION-017
      it "redirects to the sign in page" do
        post unblock_escalation_project_agent_runs_path(project), params: { pull_request_id: escalated_pr.id }

        expect(response).to redirect_to(new_user_session_path)
        expect(escalated_pr.reload.pr_review_phase).to eq("escalated")
      end
    end

    context "when authenticated without permission to run agents" do
      let(:outsider) { create(:user) }

      before { sign_in outsider }

      # @spec PR-ESCALATION-017
      it "refuses the unblock" do
        post unblock_escalation_project_agent_runs_path(project), params: { pull_request_id: escalated_pr.id }

        expect(response).not_to have_http_status(:ok)
        expect(escalated_pr.reload.pr_review_phase).to eq("escalated")
      end
    end

    context "when authenticated" do
      before do
        sign_in user
        stub_request(:delete, %r{https://api\.github\.com/repos/.+/issues/88/labels/paid-escalated})
          .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
      end

      # @spec PR-ESCALATION-014
      it "clears the escalation without enqueueing a run" do
        expect {
          post unblock_escalation_project_agent_runs_path(project), params: { pull_request_id: escalated_pr.id }
        }.not_to change(AgentRun, :count)

        escalated_pr.reload
        expect(escalated_pr.pr_review_phase).to eq("restarted")
        expect(escalated_pr.pr_escalation_reason).to be_nil
        expect(escalated_pr.draft_review_count).to eq(0)
        expect(response).to redirect_to(dashboard_path)
        expect(flash[:notice]).to include("unblocked")
      end

      # @spec PR-ESCALATION-015
      it "refuses to unblock a closed pull request" do
        escalated_pr.update!(github_state: "closed")

        post unblock_escalation_project_agent_runs_path(project), params: { pull_request_id: escalated_pr.id }

        escalated_pr.reload
        expect(escalated_pr.pr_review_phase).to eq("escalated")
        expect(escalated_pr.draft_review_count).to eq(12)
        expect(flash[:alert]).to be_present
      end

      # @spec PR-ESCALATION-022
      it "names the project in the unblock confirmation" do
        post unblock_escalation_project_agent_runs_path(project), params: { pull_request_id: escalated_pr.id }

        expect(flash[:notice]).to include("#{project.full_name}#88")
      end

      # @spec PR-ESCALATION-022 @spec PR-ESCALATION-023
      it "names the project and where to release the pause when the pull request stays operator-paused" do
        escalated_pr.update!(auto_continue_paused: true)

        post unblock_escalation_project_agent_runs_path(project), params: { pull_request_id: escalated_pr.id }

        expect(flash[:notice]).to include("#{project.full_name}#88")
        expect(flash[:notice]).to include("auto-continue is still paused")
        expect(flash[:notice]).to include("project page")
      end

      # @spec PR-ESCALATION-022
      it "names the project when refusing the unblock" do
        escalated_pr.update!(github_state: "closed")

        post unblock_escalation_project_agent_runs_path(project), params: { pull_request_id: escalated_pr.id }

        expect(flash[:alert]).to include("#{project.full_name}#88")
      end

      # @spec OPERATOR-INBOX-002C
      it "redirects back to the inbox when return_to points there" do
        post unblock_escalation_project_agent_runs_path(project),
          params: {
            pull_request_id: escalated_pr.id,
            return_to: inbox_path(kind: Inbox::Queue::ESCALATED_PR_KIND)
          }

        expect(response).to redirect_to(inbox_path(kind: Inbox::Queue::ESCALATED_PR_KIND))
      end

      # @spec OPERATOR-INBOX-002C
      it "ignores an external return_to and falls back to the dashboard" do
        post unblock_escalation_project_agent_runs_path(project),
          params: { pull_request_id: escalated_pr.id, return_to: "https://evil.example.com" }

        expect(response).to redirect_to(dashboard_path)
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/resume_manual_review" do
    let(:parked_issue) do
      create(:issue,
        project: project,
        github_number: 89,
        title: "Fix flaky specs",
        paid_state: "manual_review",
        manual_review_reason: "Paid reached the configured limit of enhancement re-evaluation rounds.")
    end

    context "when not authenticated" do
      # @spec OPERATOR-INBOX-002D
      it "redirects to the sign in page" do
        post resume_manual_review_project_agent_runs_path(project), params: { issue_id: parked_issue.id }

        expect(response).to redirect_to(new_user_session_path)
        expect(parked_issue.reload.paid_state).to eq("manual_review")
      end
    end

    context "when authenticated without permission to run agents" do
      let(:outsider) { create(:user) }

      before { sign_in outsider }

      # @spec OPERATOR-INBOX-002D
      it "refuses to queue a run" do
        post resume_manual_review_project_agent_runs_path(project), params: { issue_id: parked_issue.id }

        expect(response).not_to have_http_status(:ok)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      # @spec ISSUE-ENHANCEMENT-011 @spec OPERATOR-INBOX-002D
      it "queues a manual enhance_issue run for the parked issue" do
        expect {
          post resume_manual_review_project_agent_runs_path(project), params: { issue_id: parked_issue.id }
        }.to change(AgentRun, :count).by(1)

        agent_run = AgentRun.last
        expect(agent_run.issue).to eq(parked_issue)
        expect(agent_run.goal).to eq("enhance_issue")
        expect(agent_run.trigger_type).to eq("manual")
        expect(response).to redirect_to(dashboard_path)
      end

      # @spec ISSUE-ENHANCEMENT-011 @spec OPERATOR-INBOX-002D
      it "refuses when queued work for the issue still needs reconciliation" do
        create(:agent_run, :queued, project: project, issue: parked_issue)

        expect {
          post resume_manual_review_project_agent_runs_path(project), params: { issue_id: parked_issue.id }
        }.not_to change(AgentRun, :count)

        expect(flash[:alert]).to include("must be reconciled")
      end

      # @spec ISSUE-ENHANCEMENT-011 @spec ISSUE-ENHANCEMENT-012 @spec OPERATOR-INBOX-002D
      it "moves the issue out of manual_review at queue time, clearing the inbox lane and badge count" do
        gated_project = create(:project, account: account, github_token: github_token, created_by: user,
          owner: "acme", repo: "lane", auto_pick_enabled: true, active: true)
        parked = create(:issue, project: gated_project, github_number: 90, paid_state: "manual_review",
          manual_review_reason: "Round limit reached.")

        entries = Inbox::Queue.call(user: user, kind: Inbox::Queue::MANUAL_REVIEW_KIND)
        expect(entries.map(&:issue)).to include(parked)
        expect(Inbox::Count.call(user: user)).to eq(1)

        post resume_manual_review_project_agent_runs_path(gated_project), params: { issue_id: parked.id }

        parked.reload
        expect(parked.paid_state).to eq("in_progress")
        expect(parked.manual_review_started_at).to be_nil
        expect(parked.manual_review_reason).to be_nil
        expect(Inbox::Queue.call(user: user, kind: Inbox::Queue::MANUAL_REVIEW_KIND)).to be_empty
        expect(Inbox::Count.call(user: user)).to eq(0)
      end

      # @spec ISSUE-ENHANCEMENT-011 @spec OPERATOR-INBOX-002D
      it "keeps the issue in manual_review when the budget blocks run creation" do
        create(:cost_budget, :hard_stop, :daily, project: project,
          limit_cents: 100, current_usage_cents: 200,
          period_started_at: Time.current.beginning_of_day)

        expect {
          post resume_manual_review_project_agent_runs_path(project), params: { issue_id: parked_issue.id }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to include("budget has been reached")
        expect(parked_issue.reload.paid_state).to eq("manual_review")
        expect(parked_issue.reload.manual_review_reason).to be_present
      end

      # @spec ISSUE-ENHANCEMENT-011 @spec OPERATOR-INBOX-002D
      it "keeps the issue in manual_review when no runnable runner can be resolved" do
        owner = project.effective_owner
        allow(UserSetting).to receive(:enabled_agent_runners).with(owner, identifiers: true).and_return([])
        allow(owner.settings).to receive(:runner_priority).with(identifiers: true).and_return([])
        allow(Runner).to receive(:for_identifier).and_return(nil)

        expect {
          post resume_manual_review_project_agent_runs_path(project), params: { issue_id: parked_issue.id }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(dashboard_path)
        parked_issue.reload
        expect(parked_issue.paid_state).to eq("manual_review")
        expect(parked_issue.manual_review_started_at).to be_present
        expect(parked_issue.manual_review_reason).to be_present
      end

      # @spec OPERATOR-INBOX-002D
      it "refuses when no issue is selected" do
        post resume_manual_review_project_agent_runs_path(project), params: {}

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to eq("Please select an issue.")
      end

      # @spec ISSUE-ENHANCEMENT-011 @spec OPERATOR-INBOX-002D
      it "degrades gracefully when a stale click re-submits after the issue left manual_review" do
        parked_issue.update!(paid_state: "in_progress")

        expect {
          post resume_manual_review_project_agent_runs_path(project), params: { issue_id: parked_issue.id }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to eq("This issue is no longer waiting for manual review.")
      end

      # @spec OPERATOR-INBOX-002D
      it "refuses an issue that is not in manual_review" do
        other_issue = create(:issue, project: project, paid_state: "new")

        expect {
          post resume_manual_review_project_agent_runs_path(project), params: { issue_id: other_issue.id }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(dashboard_path)
      end

      # @spec OPERATOR-INBOX-002D
      it "redirects back to the inbox on success when return_to points there" do
        post resume_manual_review_project_agent_runs_path(project),
          params: {
            issue_id: parked_issue.id,
            return_to: inbox_path(kind: Inbox::Queue::MANUAL_REVIEW_KIND)
          }

        expect(response).to redirect_to(inbox_path(kind: Inbox::Queue::MANUAL_REVIEW_KIND))
      end

      # @spec OPERATOR-INBOX-002D
      it "falls back to the dashboard on success when no return_to is supplied" do
        post resume_manual_review_project_agent_runs_path(project),
          params: { issue_id: parked_issue.id }

        expect(response).to redirect_to(dashboard_path)
      end

      # @spec OPERATOR-INBOX-002D
      it "ignores an external return_to and falls back to the dashboard on success" do
        post resume_manual_review_project_agent_runs_path(project),
          params: { issue_id: parked_issue.id, return_to: "https://evil.example.com" }

        expect(response).to redirect_to(dashboard_path)
      end

      # @spec OPERATOR-INBOX-002D
      it "redirects back to the inbox on failure when return_to points there" do
        post resume_manual_review_project_agent_runs_path(project),
          params: { return_to: inbox_path(kind: Inbox::Queue::MANUAL_REVIEW_KIND) }

        expect(response).to redirect_to(inbox_path(kind: Inbox::Queue::MANUAL_REVIEW_KIND))
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/resolve_reopen_review" do
    let(:reopened_issue) do
      create(:issue, project: project, github_number: 4604, paid_state: "manual_review",
        manual_review_reason: Issue::REOPEN_REVIEW_REQUIRED_REASON,
        github_updated_at: Time.current.change(usec: 0))
    end

    before { sign_in user }

    # @spec ISSUE-REOPEN-REVIEW-005 @spec OPERATOR-INBOX-002L
    it "records reopen validation instead of queuing enhancement work" do
      expect {
        post resolve_reopen_review_project_agent_runs_path(project), params: {
          issue_id: reopened_issue.id, revision: reopened_issue.github_updated_at.iso8601,
          reason: "The reopened scope still needs live validation evidence."
        }
      }.not_to change(AgentRun, :count)

      expect(reopened_issue.reload.paid_state).to eq("new")
      expect(AccountActivityEvent.last.metadata).to include("reopen_review" => "resume_work")
    end

    # @spec ISSUE-REOPEN-REVIEW-005 @spec OPERATOR-INBOX-002L
    it "keeps the review hold for a stale or double-submitted decision" do
      post resolve_reopen_review_project_agent_runs_path(project), params: {
        issue_id: reopened_issue.id, revision: "stale", reason: "Need evidence."
      }
      expect(reopened_issue.reload).to be_reopen_review_pending

      revision = reopened_issue.github_updated_at.iso8601
      post resolve_reopen_review_project_agent_runs_path(project), params: {
        issue_id: reopened_issue.id, revision:, reason: "Need evidence."
      }
      expect(reopened_issue.reload.paid_state).to eq("new")

      expect {
        post resolve_reopen_review_project_agent_runs_path(project), params: {
          issue_id: reopened_issue.id, revision:, reason: "Need evidence."
        }
      }.not_to change(AccountActivityEvent, :count)
    end
  end

  describe "POST /projects/:project_id/agent_runs/authorize_scanner_remediation" do
    let(:recurrent_issue) do
      create(:issue, project: project, github_number: 4732, source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE,
        paid_state: "manual_review", manual_review_reason: "Code-scanning alert #1 recurred.")
    end

    before { create(:code_scanning_remediation_attempt, issue: recurrent_issue, status: "verification_failed") }

    context "when not authenticated" do
      # @spec OPERATOR-INBOX-002L
      it "redirects to the sign in page" do
        post authorize_scanner_remediation_project_agent_runs_path(project), params: { issue_id: recurrent_issue.id }

        expect(response).to redirect_to(new_user_session_path)
        expect(recurrent_issue.reload.paid_state).to eq("manual_review")
      end
    end

    context "when authenticated without permission to run agents" do
      let(:outsider) { create(:user) }

      before { sign_in outsider }

      # @spec OPERATOR-INBOX-002L
      it "refuses to queue a run" do
        post authorize_scanner_remediation_project_agent_runs_path(project), params: { issue_id: recurrent_issue.id }

        expect(response).not_to have_http_status(:ok)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      # @spec OPERATOR-INBOX-002L
      it "queues a manual create_pr run for the scanner-confirmed recurrence and clears the hold" do
        expect {
          post authorize_scanner_remediation_project_agent_runs_path(project), params: { issue_id: recurrent_issue.id }
        }.to change(AgentRun, :count).by(1)

        agent_run = AgentRun.last
        expect(agent_run.issue).to eq(recurrent_issue)
        expect(agent_run.goal).to eq("create_pr")
        expect(agent_run.trigger_type).to eq("manual")
        expect(recurrent_issue.reload.paid_state).to eq("in_progress")
      end

      # @spec OPERATOR-INBOX-002L
      it "refuses a scanner attempt that is still pending verification, not confirmed recurrent" do
        pending_issue = create(:issue, project: project, github_number: 4733,
          source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE, paid_state: "manual_review")
        create(:code_scanning_remediation_attempt, issue: pending_issue, status: "verification_blocked")

        expect {
          post authorize_scanner_remediation_project_agent_runs_path(project), params: { issue_id: pending_issue.id }
        }.not_to change(AgentRun, :count)

        expect(pending_issue.reload.paid_state).to eq("manual_review")
      end

      # @spec OPERATOR-INBOX-002L
      it "refuses a non-scanner manual-review hold" do
        enhancement_issue = create(:issue, project: project, github_number: 4734, paid_state: "manual_review",
          manual_review_reason: "Round limit reached.")

        expect {
          post authorize_scanner_remediation_project_agent_runs_path(project), params: { issue_id: enhancement_issue.id }
        }.not_to change(AgentRun, :count)
      end

      # @spec OPERATOR-INBOX-002L
      it "refuses when queued work for the issue still needs reconciliation" do
        create(:agent_run, :queued, :enhance_issue_goal, project: project, issue: recurrent_issue)

        expect {
          post authorize_scanner_remediation_project_agent_runs_path(project), params: { issue_id: recurrent_issue.id }
        }.not_to change(AgentRun, :count)

        expect(flash[:alert]).to include("must be reconciled")
      end

      # @spec OPERATOR-INBOX-002L
      it "refuses when no issue is selected" do
        post authorize_scanner_remediation_project_agent_runs_path(project), params: {}

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to eq("Please select an issue.")
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/clear_retry_abandonment" do
    let(:capped_issue) do
      create(:issue,
        project: project,
        github_number: 91,
        title: "Capped issue",
        runner_retry_abandoned_at: 1.hour.ago,
        runner_retry_abandon_reason: "All available runners reached the per-issue retry cap (3).")
    end

    context "when not authenticated" do
      # @spec OPERATOR-INBOX-002E
      it "redirects to the sign in page" do
        post clear_retry_abandonment_project_agent_runs_path(project), params: { issue_id: capped_issue.id }

        expect(response).to redirect_to(new_user_session_path)
        expect(capped_issue.reload.runner_retry_abandoned_at).to be_present
      end
    end

    context "when authenticated without permission to run agents" do
      let(:outsider) { create(:user) }

      before { sign_in outsider }

      # @spec OPERATOR-INBOX-002E
      it "refuses the clear" do
        post clear_retry_abandonment_project_agent_runs_path(project), params: { issue_id: capped_issue.id }

        expect(response).not_to have_http_status(:ok)
        expect(capped_issue.reload.runner_retry_abandoned_at).to be_present
      end
    end

    context "when authenticated" do
      before { sign_in user }

      # @spec OPERATOR-INBOX-002E
      it "clears the runner-retry abandonment so the issue leaves the inbox lane" do
        expect {
          post clear_retry_abandonment_project_agent_runs_path(project), params: { issue_id: capped_issue.id }
        }.not_to change(AgentRun, :count)

        capped_issue.reload
        expect(capped_issue.runner_retry_abandoned_at).to be_nil
        expect(capped_issue.runner_retry_abandon_reason).to be_nil
        expect(capped_issue.runner_retry_abandoned?).to be(false)
        expect(response).to redirect_to(dashboard_path)
        expect(flash[:notice]).to include("Cleared the retry-cap flag")
        expect(flash[:notice]).to include("#{project.full_name}#91")
      end

      # @spec OPERATOR-INBOX-002G
      it "resets the failure-count window so a lifted cap is not instantly re-tripped (#4092)" do
        create(:agent_run, :failed, project: project, issue: capped_issue, goal: "create_pr",
          runners_attempted: [ { "runner" => "claude_code", "success" => false, "error_type" => "error" } ])

        post clear_retry_abandonment_project_agent_runs_path(project), params: { issue_id: capped_issue.id }

        capped_issue.reload
        expect(capped_issue.runner_retry_failure_window_reset_at).to be_present
        capped = AgentRuns::IssueRunnerRetryCap.capped_runner_keys(
          project: project, issue: capped_issue, goal: "create_pr", cap: 1
        )
        expect(capped).to be_empty
      end

      # @spec OPERATOR-INBOX-002E
      it "removes the cleared issue from the retry_limited inbox lane and invalidates the badge count" do
        gated_project = create(:project, account: account, github_token: github_token, created_by: user,
          auto_pick_enabled: true, active: true)
        capped = create(:issue, project: gated_project, github_number: 92,
          runner_retry_abandoned_at: 1.hour.ago,
          runner_retry_abandon_reason: "All available runners reached the per-issue retry cap (3).")

        expect(Inbox::Queue.call(user: user, kind: Inbox::Queue::RETRY_LIMITED_KIND).map(&:issue)).to include(capped)
        expect(Inbox::Count.call(user: user)).to be >= 1

        post clear_retry_abandonment_project_agent_runs_path(gated_project), params: { issue_id: capped.id }

        capped.reload
        expect(capped.runner_retry_abandoned_at).to be_nil
        expect(Inbox::Queue.call(user: user, kind: Inbox::Queue::RETRY_LIMITED_KIND).map(&:issue)).not_to include(capped)
      end

      # @spec OPERATOR-INBOX-002E
      it "clears the flag for a Push Blocked (push-permission) abandonment" do
        push_blocked = create(:issue, project: project, github_number: 93,
          runner_retry_abandoned_at: 1.hour.ago,
          runner_retry_abandon_reason: "#{Issue::PUSH_PERMISSION_ABANDON_PREFIX} missing workflows permission")

        post clear_retry_abandonment_project_agent_runs_path(project), params: { issue_id: push_blocked.id }

        push_blocked.reload
        expect(push_blocked.runner_retry_abandoned_at).to be_nil
        expect(push_blocked.runner_retry_abandon_reason).to be_nil
      end

      # @spec OPERATOR-INBOX-002E
      it "redirects back to the inbox when return_to points there" do
        post clear_retry_abandonment_project_agent_runs_path(project),
          params: {
            issue_id: capped_issue.id,
            return_to: inbox_path(kind: Inbox::Queue::RETRY_LIMITED_KIND)
          }

        expect(response).to redirect_to(inbox_path(kind: Inbox::Queue::RETRY_LIMITED_KIND))
        expect(capped_issue.reload.runner_retry_abandoned_at).to be_nil
      end

      # @spec OPERATOR-INBOX-002E
      it "ignores an external return_to and falls back to the dashboard" do
        post clear_retry_abandonment_project_agent_runs_path(project),
          params: { issue_id: capped_issue.id, return_to: "https://evil.example.com" }

        expect(response).to redirect_to(dashboard_path)
        expect(capped_issue.reload.runner_retry_abandoned_at).to be_nil
      end

      # @spec OPERATOR-INBOX-002E
      it "refuses when no issue is selected" do
        post clear_retry_abandonment_project_agent_runs_path(project), params: {}

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to eq("Please select an issue.")
      end

      # @spec OPERATOR-INBOX-002E
      it "refuses when the issue is not currently flagged (stale click after auto-clear)" do
        capped_issue.update!(runner_retry_abandoned_at: nil, runner_retry_abandon_reason: nil)

        expect {
          post clear_retry_abandonment_project_agent_runs_path(project), params: { issue_id: capped_issue.id }
        }.not_to change { capped_issue.reload.runner_retry_abandoned_at }

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to eq("This issue is no longer flagged as retry-abandoned.")
      end

      # @spec OPERATOR-INBOX-002E
      it "refuses an issue that belongs to a different project" do
        other_project = create(:project, account: account, github_token: github_token, created_by: user)
        other_capped = create(:issue, project: other_project, github_number: 94,
          runner_retry_abandoned_at: 1.hour.ago,
          runner_retry_abandon_reason: "All available runners reached the per-issue retry cap (3).")

        expect {
          post clear_retry_abandonment_project_agent_runs_path(project), params: { issue_id: other_capped.id }
        }.not_to change { other_capped.reload.runner_retry_abandoned_at }

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to eq("This issue is no longer flagged as retry-abandoned.")
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/toggle_auto_continue_pause" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: 1 }
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      let(:pr) { create(:issue, :pull_request, project: project, github_number: 77, title: "Fix styles") }

      before { sign_in user }

      it "pauses auto-continue for a PR" do
        expect(pr.auto_continue_paused).to be false

        post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(pr.reload.auto_continue_paused).to be true
        expect(response).to redirect_to(project_path(project))
        expect(flash[:notice]).to include("paused")
      end

      it "resumes auto-continue for a paused PR" do
        pr.update!(auto_continue_paused: true)

        post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(pr.reload.auto_continue_paused).to be false
        expect(response).to redirect_to(project_path(project))
        expect(flash[:notice]).to include("resumed")
      end

      it "enqueues an agent run when resuming" do
        pr.update!(auto_continue_paused: true)

        expect {
          post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }
        }.to change(AgentRun, :count).by(1)

        run = AgentRun.last
        expect(run.source_pull_request_number).to eq(pr.github_number)
        expect(run.status).to eq("queued")
        expect(run.goal).to eq("create_pr")
        expect(run.trigger_type).to eq("automatic")
      end

      it "inherits manual priority when resuming after a manual run timed out" do
        pr.update!(auto_continue_paused: true)
        create(:agent_run, :timeout, :manual, project: project,
          source_pull_request_number: pr.github_number,
          goal: "create_pr",
          completed_at: 5.minutes.ago)

        expect {
          post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }
        }.to change(AgentRun, :count).by(1)

        run = AgentRun.last
        expect(run.source_pull_request_number).to eq(pr.github_number)
        expect(run.status).to eq("queued")
        expect(run.goal).to eq("create_pr")
        expect(run.trigger_type).to eq("manual")
      end

      it "enqueues ProcessRunQueueJob when resuming" do
        pr.update!(auto_continue_paused: true)

        expect {
          post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }
        }.to have_enqueued_job(ProcessRunQueueJob)
      end

      it "does not enqueue an agent run when resuming if no providers are available" do
        pr.update!(auto_continue_paused: true)

        allow(AgentRun).to receive(:create!)
          .and_raise(Projects::AgentRunsController::NoRunnableRunnerError, "No runnable runner")

        expect {
          expect {
            post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }
          }.not_to change(AgentRun, :count)
        }.not_to have_enqueued_job(ProcessRunQueueJob)

        expect(pr.reload.auto_continue_paused).to be false
        expect(flash[:notice]).to include("runner")
      end

      it "does not enqueue an agent run when resuming if an active run already exists" do
        pr.update!(auto_continue_paused: true)

        constraint_error = ActiveRecord::RecordNotUnique.new("idx_agent_runs_unique_active_pr")
        allow(AgentRun).to receive(:create!).and_raise(constraint_error)

        expect {
          expect {
            post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }
          }.not_to change(AgentRun, :count)
        }.not_to have_enqueued_job(ProcessRunQueueJob)

        expect(pr.reload.auto_continue_paused).to be false
        expect(flash[:notice]).to include("already queued or in progress")
      end

      it "does not enqueue an agent run when pausing" do
        expect(pr.auto_continue_paused).to be false

        expect {
          post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }
        }.not_to change(AgentRun, :count)
      end

      it "cancels queued automatic runs when pausing" do
        queued_run = create(:agent_run, :queued, :automatic, project: project,
          source_pull_request_number: 77, custom_prompt: "Fix PR")

        post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(queued_run.reload.status).to eq("cancelled")
      end

      it "does not cancel queued manual runs when pausing" do
        manual_run = create(:agent_run, :queued, :manual, project: project,
          source_pull_request_number: 77, custom_prompt: "Manual fix")

        post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(manual_run.reload.status).to eq("queued")
      end

      it "does not cancel runs when resuming" do
        pr.update!(auto_continue_paused: true)
        queued_run = create(:agent_run, :queued, :automatic, project: project,
          source_pull_request_number: 77, custom_prompt: "Fix PR")

        post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: pr.id }

        expect(queued_run.reload.status).to eq("queued")
      end

      it "redirects with error when no pull request selected" do
        post toggle_auto_continue_pause_project_agent_runs_path(project)
        expect(response).to redirect_to(project_path(project))
        expect(flash[:alert]).to include("Please select a pull request")
      end

      it "redirects with error when pull_request_id is invalid" do
        post toggle_auto_continue_pause_project_agent_runs_path(project), params: { pull_request_id: 999_999 }
        expect(response).to redirect_to(project_path(project))
        expect(flash[:alert]).to include("Please select a pull request")
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/:id/cancel" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        agent_run = create(:agent_run, :running, project: project)
        post cancel_project_agent_run_path(project, agent_run)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "cancels an active run and enqueues background cleanup" do
        agent_run = create(:agent_run, :running, project: project)

        expect {
          post cancel_project_agent_run_path(project, agent_run)
        }.to have_enqueued_job(AgentRunCancellationJob).with(agent_run.id)

        expect(agent_run.reload.status).to eq("cancelled")
        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:notice]).to eq("Agent run cancelled.")
      end

      it "cancels a paused run and enqueues background cleanup" do
        agent_run = create(:agent_run, project: project, status: "paused", paused_at: Time.current,
          guardrail_violation_type: "cost_limit")

        expect {
          post cancel_project_agent_run_path(project, agent_run)
        }.to have_enqueued_job(AgentRunCancellationJob).with(agent_run.id)

        expect(agent_run.reload.status).to eq("cancelled")
        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:notice]).to eq("Agent run cancelled.")
      end

      it "redirects with notice when run is no longer active" do
        agent_run = create(:agent_run, :failed, project: project)

        post cancel_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:notice]).to eq("Agent run is no longer active.")
      end

      it "does not allow cancelling runs from other accounts" do
        other_account = create(:account)
        other_token = create(:github_token, :without_creator, account: other_account)
        other_project = create(:project, :without_creator, account: other_account, github_token: other_token)
        other_run = create(:agent_run, :running, project: other_project)

        post cancel_project_agent_run_path(other_project, other_run)

        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/:id/resume" do
    context "when authenticated" do
      before { sign_in user }

      it "re-queues a paused run and enqueues ProcessRunQueueJob" do
        agent_run = create(:agent_run, project: project, status: "paused", paused_at: Time.current,
          guardrail_violation_type: "time_limit", temporal_workflow_id: "workflow-123", temporal_run_id: "run-123")
        allow(AgentRuns::Cancel).to receive(:call)

        expect {
          post resume_project_agent_run_path(project, agent_run)
        }.to have_enqueued_job(ProcessRunQueueJob)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:notice]).to eq("Agent run resumed and re-queued.")
        expect(AgentRuns::Cancel).to have_received(:call).with(agent_run: agent_run, skip_status_update: true)

        agent_run.reload
        expect(agent_run.status).to eq("queued")
        expect(agent_run.paused_at).to be_nil
        expect(agent_run.guardrail_violation_type).to be_nil
        expect(agent_run.temporal_workflow_id).to be_nil
        expect(agent_run.temporal_run_id).to be_nil
        expect(OrchestrationDecision.last.actor).to eq("manual_resume")
      end

      it "rejects non-paused runs" do
        agent_run = create(:agent_run, :running, project: project)

        post resume_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:alert]).to eq("Only paused runs can be resumed.")

        agent_run.reload
        expect(agent_run.status).to eq("running")
      end

      it "does not resume when the previous workflow cannot be cancelled" do
        agent_run = create(:agent_run, project: project, status: "paused", paused_at: Time.current,
          guardrail_violation_type: "time_limit", temporal_workflow_id: "workflow-123", temporal_run_id: "run-123")
        allow(AgentRuns::Cancel).to receive(:call).and_raise(StandardError, "Temporal RPC error")

        expect {
          post resume_project_agent_run_path(project, agent_run)
        }.not_to have_enqueued_job(ProcessRunQueueJob)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:alert]).to eq("Unable to resume until the previous execution is cancelled. Please try again.")

        agent_run.reload
        expect(agent_run.status).to eq("paused")
        expect(agent_run.temporal_workflow_id).to eq("workflow-123")
        expect(agent_run.temporal_run_id).to eq("run-123")
      end

      it "falls back to the agent run path for an absolute return_to URL" do
        agent_run = create(:agent_run, project: project, status: "paused", paused_at: Time.current,
          guardrail_violation_type: "time_limit")
        allow(AgentRuns::Cancel).to receive(:call)

        post resume_project_agent_run_path(project, agent_run), params: { return_to: "https://evil.test" }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:notice]).to eq("Agent run resumed and re-queued.")
      end

      it "falls back to the agent run path for a protocol-relative return_to URL" do
        agent_run = create(:agent_run, project: project, status: "paused", paused_at: Time.current,
          guardrail_violation_type: "time_limit")
        allow(AgentRuns::Cancel).to receive(:call)

        post resume_project_agent_run_path(project, agent_run), params: { return_to: "//evil.test" }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:notice]).to eq("Agent run resumed and re-queued.")
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/:id/terminate" do
    context "when authenticated" do
      before { sign_in user }

      it "cancels a paused run without marking it failed" do
        agent_run = create(:agent_run, project: project, status: "paused", paused_at: Time.current,
          guardrail_violation_type: "cost_limit")
        allow(AgentRuns::Cancel).to receive(:call)

        post terminate_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:notice]).to eq("Agent run terminated.")
        expect(AgentRuns::Cancel).to have_received(:call).with(agent_run: agent_run, skip_status_update: true)

        agent_run.reload
        expect(agent_run.status).to eq("cancelled")
        expect(agent_run.error_message).to include("cost_limit")
      end

      it "uses the persisted violation context when the guardrail type column is blank" do
        agent_run = create(:agent_run, project: project, status: "paused", paused_at: Time.current,
          guardrail_violation_type: nil, guardrail_context: { "violation_type" => "time_limit" })
        allow(AgentRuns::Cancel).to receive(:call)

        post terminate_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))

        agent_run.reload
        expect(agent_run.status).to eq("cancelled")
        expect(agent_run.error_message).to eq("Terminated after guardrail violation: time_limit")
      end

      it "falls back to unknown when no guardrail type is stored" do
        agent_run = create(:agent_run, project: project, status: "paused", paused_at: Time.current,
          guardrail_violation_type: nil, guardrail_context: {})
        allow(AgentRuns::Cancel).to receive(:call)

        post terminate_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))

        agent_run.reload
        expect(agent_run.status).to eq("cancelled")
        expect(agent_run.error_message).to eq("Terminated after guardrail violation: unknown")
      end

      it "rejects non-paused runs" do
        agent_run = create(:agent_run, :completed, project: project)

        post terminate_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:alert]).to eq("The agent run state changed and could not be terminated.")
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/:id/retry" do
    it "keeps in-place rate recovery as the only owner" do # @spec AGENT-RETRY-020
      sign_in user
      original = create(:agent_run, project:, status: "rate_limited", rate_limited_until: 10.minutes.from_now)
      expect { post retry_project_agent_run_path(project, original) }.not_to change(AgentRun, :count)
      expect(original.reload).to be_recoverable_rate_limited
      expect(flash[:alert]).to include("scheduled")
    end

    it "refuses an old review retry after a newer follow-up and preserves the new result" do # @spec FOCUSED-RUN-021
      sign_in user
      pr = create(:issue, :pull_request, project:, github_number: 42)
      original = create(:agent_run, project:, issue: pr, goal: "create_pr", source_pull_request_number: 42,
        status: "no_output", error_message: "no_changes", external_metadata: {
          "review_thread_assessment" => { "status" => "inconclusive" }
        })
      AgentRuns::AdmissionInbox.publish(original, "Review verification needs attention", "Review the result")
      create(:agent_run, :completed, project:, issue: pr, source_pull_request_number: 42, goal: "create_pr")
      expect { post retry_project_agent_run_path(project, original) }.not_to change(AgentRun, :count)
      expect(flash[:alert]).to include("newer")
      expect(Notification.active.blocking.exists?(subject: original)).to be false
    end

    it "refuses a second retry of the same finished source" do # @spec AGENT-RETRY-020
      sign_in user
      original = create(:agent_run, :failed, project:)
      post retry_project_agent_run_path(project, original)
      expect(original.reload).to be_retried
      expect { post retry_project_agent_run_path(project, original) }.not_to change(AgentRun, :count)
    end

    # @spec RUNNER-FALLBACK-016
    it "keeps an unavailable explicit retry host visible rather than selecting inherit" do
      sign_in user
      host = create(:docker_host, :local, account: account, enabled: false)
      original = create(:agent_run, :failed, project: project,
        external_metadata: { "container_host_selection" => { "explicit_host" => host.identifier } })

      get project_agent_run_path(project, original)

      option = Nokogiri::HTML(response.body).at_css("#retry-host-#{original.id} option[selected]")
      expect(option&.[]("value")).to eq(host.identifier)
      expect(option&.text).to include("unavailable")
    end

    # @spec RUNNER-FALLBACK-016
    it "requires an explicit replacement when the selected-only runner was deleted" do
      sign_in user
      runner = project.effective_owner.runners.find_by!(runner_key: "claude")
      original = create(:agent_run, :failed, project: project, runner: runner,
        external_metadata: { "runner_selection_mode" => "selected_only" })
      original.update_column(:runner_id, nil)

      expect { post retry_project_agent_run_path(project, original) }.not_to change(AgentRun, :count)
      expect(flash[:alert]).to include("Choose a replacement runner")
    end

    # @spec RUNNER-FALLBACK-016 RUNNER-FALLBACK-027
    it "preserves selected-only routing, privacy and explicit placement on a plain retry" do
      sign_in user
      runner = project.effective_owner.runners.find_by!(runner_key: "claude")
      create(:runner_credential, account:, created_by: project.effective_owner,
        runner_key: "claude", token: file_fixture("claude_credentials_valid.json").read)
      host = create(:docker_host, :local, account: account)
      original = create(:agent_run, :failed, project: project, runner: runner,
        external_metadata: {
          "runner_selection_mode" => "selected_only",
          "zdr_required" => true,
          "container_host_selection" => { "explicit_host" => host.identifier }
        })

      post retry_project_agent_run_path(project, original)

      retried = AgentRun.last
      expect(retried.id).not_to eq(original.id)
      expect(retried).to be_selected_runner_only
      expect(retried.external_metadata).to include("zdr_required" => true)
      expect(retried.container_host_selection).to include("explicit_host" => host.identifier)
    end

    context "when not authenticated" do
      it "redirects to the sign in page" do
        agent_run = create(:agent_run, :failed, project: project)
        post retry_project_agent_run_path(project, agent_run)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "creates a new queued run from a failed run" do
        agent_run = create(:agent_run, :failed, project: project, agent_type: "claude_code")

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to change(AgentRun, :count).by(1)

        new_run = AgentRun.last
        expect(new_run.status).to eq("queued")
        expect(new_run.project).to eq(project)
        expect(new_run.issue).to eq(agent_run.issue)
        expect(new_run.initiating_user).to eq(user)
        expect(new_run.agent_type).to eq("claude_code")
        expect(response).to redirect_to(project_agent_run_path(project, new_run))
      end

      # @spec MAINT-015
      it "preserves a maintenance run's resolved revision on retry" do
        agent_run = create(:agent_run, :failed, project:, goal: "maintenance", issue: nil,
          custom_prompt: "Audit workflow A", maintenance_objective: "unnecessary_code",
          maintenance_guidance: "Audit workflow A", maintenance_pinned_revision: "main",
          base_commit_sha: "a" * 40)

        post retry_project_agent_run_path(project, agent_run)

        expect(AgentRun.last.base_commit_sha).to eq("a" * 40)
      end

      # @spec ISSUE-ANALYSIS-011
      it "allows manual retry of a failed analyze_issue run even when automatic backoff is active" do
        issue = create(:issue, project: project,
          issue_analysis_next_attempt_at: 30.minutes.from_now,
          issue_analysis_backoff_set_at: Time.current)
        agent_run = create(:agent_run, :failed, project: project, issue: issue, goal: "analyze_issue", agent_type: "claude_code")

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to change(AgentRun, :count).by(1)

        expect(AgentRun.last.trigger_type).to eq("manual")
        expect(response).to redirect_to(project_agent_run_path(project, AgentRun.last))
      end

      it "marks the original run as retried" do
        agent_run = create(:agent_run, :failed, project: project)

        post retry_project_agent_run_path(project, agent_run)

        expect(agent_run.reload.status).to eq("retried")
      end

      it "records a revision-scoped no-progress hold release on an authorized retry" do # @spec NO-OUTPUT-ISSUE-009
        issue = create(:issue, project:)
        revisions = {
          "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
          "outcome" => "recommend_close"
        }
        2.times do
          create(:agent_run, :completed, :automatic, project:, issue:, goal: "create_pr", auto_pick: true,
            pull_request_number: nil, pull_request_url: nil, result_commit_sha: nil,
            reconciliation: { "no_progress" => revisions })
        end

        post retry_project_agent_run_path(project, AgentRun.last)

        retry_run = AgentRun.last
        expect(retry_run.reconciliation).to eq(
          "no_progress_hold_release" => revisions.except("outcome")
        )
        retry_run.update!(status: "completed", result_commit_sha: nil, pull_request_number: nil)
        expect(Issues::NoProgressCreatePrHold.held_issue_ids(project)).to be_empty
      end

      it "carries the original run's review_depth_snapshot forward on retry" do # @spec REVIEW-DEPTH-006
        allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
        agent_run = create(:agent_run, :failed, :review_goal, project: project, review_depth_snapshot: "thorough")
        project.update!(review_settings: {
          "enabled" => true,
          "methods" => { "paid_agent" => { "enabled" => true, "review_depth" => "focused" } }
        })

        post retry_project_agent_run_path(project, agent_run)

        expect(AgentRun.last.goal).to eq("review")
        expect(AgentRun.last.review_depth_snapshot).to eq("thorough")
      end

      it "keeps the primary retry action on the original agent type" do
        user.runners.create!(runner_key: "cursor", enabled_for_agent_runs: false)
        agent_run = create(:agent_run, :failed, project: project, agent_type: "cursor")

        post retry_project_agent_run_path(project, agent_run)

        expect(AgentRun.last.agent_type).to eq("cursor")
      end

      it "creates a retry using a different configured runner" do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude cursor])
        project.effective_owner.runners.create!(runner_key: "cursor")
        agent_run = create(:agent_run, :failed, project: project, agent_type: "claude_code")

        post retry_project_agent_run_path(project, agent_run), params: { runner: "cursor" }

        new_run = AgentRun.last
        expect(new_run.agent_type).to eq("cursor")
        expect(response).to redirect_to(project_agent_run_path(project, new_run))
      end

      it "persists explicit host selection metadata on retries" do
        create_placement_ready_remote_host(project: project, identifier: "remote-host")
        codex = configure_codex_create_pr_default!(project)
        agent_run = create(:agent_run, :failed, project: project, agent_type: "codex", runner: codex)

        post retry_project_agent_run_path(project, agent_run), params: { container_host: "remote-host" }

        expect(response).to redirect_to(project_agent_run_path(project, AgentRun.last))
        expect(AgentRun.last.container_host).to be_nil
        expect(AgentRun.last.external_metadata).to include(
          "container_host_selection" => include("explicit_host" => "remote-host")
        )
      end

      it "rejects retrying with an unavailable explicit runner" do
        user.runners.create!(runner_key: "cursor", enabled_for_agent_runs: false)
        agent_run = create(:agent_run, :failed, project: project, agent_type: "claude_code")

        expect {
          post retry_project_agent_run_path(project, agent_run), params: { runner: "cursor" }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("selected runner is not available")
      end

      it "rejects retrying with a disabled explicit runner identifier" do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude opencode])
        owner = project.effective_owner
        api_key = create(:provider_api_key, user: owner, api_service_type: "openrouter")
        disabled_runner = create_opencode_runner_entry(user: owner, api_key: api_key, name: "Disabled Kimi",
          model: "moonshotai/kimi-k2-0905", enabled_for_agent_runs: false)
        create_opencode_runner_entry(user: owner, api_key: api_key, name: "Enabled Opus", model: "anthropic/claude-opus-4.1")
        agent_run = create(:agent_run, :failed, project: project, agent_type: "opencode")

        expect {
          post retry_project_agent_run_path(project, agent_run), params: { runner: disabled_runner.routing_key }
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("selected runner is not available")
      end

      it "resolves plain runner keys against enabled retry providers" do
        allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude opencode])
        owner = project.effective_owner
        api_key = create(:provider_api_key, user: owner, api_service_type: "openrouter")
        owner.runners.create!(runner_key: "opencode", enabled_for_agent_runs: false)
        enabled_runner = create_opencode_runner_entry(
          user: owner,
          api_key: api_key,
          name: "Enabled Kimi",
          model: "moonshotai/kimi-k2-0905"
        )
        agent_run = create(:agent_run, :failed, project: project, agent_type: "claude_code")

        expect {
          post retry_project_agent_run_path(project, agent_run), params: { runner: "opencode" }
        }.to change(AgentRun, :count).by(1)

        new_run = AgentRun.last
        expect(new_run.agent_type).to eq("opencode")
        expect(new_run.runner_id).to eq(enabled_runner.id)
      end

      it "preserves user-supplied custom_prompt from the original run" do
        agent_run = create(:agent_run, :failed, :with_custom_prompt, project: project)

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to change(AgentRun, :count).by(1)

        new_run = AgentRun.last
        expect(new_run.id).not_to eq(agent_run.id)
        expect(new_run.custom_prompt).to eq(agent_run.custom_prompt)
      end

      it "clears auto-generated prompt so it is rebuilt on retry" do
        agent_run = create(:agent_run, :failed, :existing_pr, project: project, custom_prompt: "# Task\n\nAuto-generated prompt")
        create(:agent_run_phase, agent_run: agent_run, phase_key: "prepare_pr_prompt", phase_group: "prompt")

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to change(AgentRun, :count).by(1)

        new_run = AgentRun.last
        expect(new_run.id).not_to eq(agent_run.id)
        expect(new_run.custom_prompt).to be_nil
      end

      it "clears auto-generated prompt even when prepare_pr_prompt phase failed" do
        agent_run = create(:agent_run, :failed, :existing_pr, project: project, custom_prompt: "# Task\n\nStale prompt")
        create(:agent_run_phase, agent_run: agent_run, phase_key: "prepare_pr_prompt", phase_group: "prompt", status: "failed")

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to change(AgentRun, :count).by(1)

        new_run = AgentRun.last
        expect(new_run.id).not_to eq(agent_run.id)
        expect(new_run.custom_prompt).to be_nil
      end

      it "preserves source_pull_request_number from the original run" do
        agent_run = create(:agent_run, :failed, :existing_pr, project: project)

        post retry_project_agent_run_path(project, agent_run)

        new_run = AgentRun.last
        expect(new_run.source_pull_request_number).to eq(agent_run.source_pull_request_number)
      end

      it "resets tdd_returned_to_test_review on a new retry run" do
        agent_run = create(:agent_run, :failed, :existing_pr, project: project,
          tdd_phase: "test_fixing",
          tdd_returned_to_test_review: true)

        post retry_project_agent_run_path(project, agent_run)

        expect(AgentRun.last.tdd_returned_to_test_review).to be(false)
      end

      it "enqueues ProcessRunQueueJob" do
        agent_run = create(:agent_run, :failed, project: project)

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to have_enqueued_job(ProcessRunQueueJob)
      end

      it "redirects with success notice" do
        agent_run = create(:agent_run, :failed, project: project)

        post retry_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, AgentRun.last))
        follow_redirect!
        expect(response.body).to include("retry")
      end

      it "allows retrying a timed-out run" do
        agent_run = create(:agent_run, :timeout, project: project)

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to change(AgentRun, :count).by(1)

        expect(AgentRun.last.status).to eq("queued")
      end

      it "allows retrying a cancelled run" do
        agent_run = create(:agent_run, :cancelled, project: project)

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to change(AgentRun, :count).by(1)

        expect(AgentRun.last.status).to eq("queued")
      end

      it "records a retry decision event" do
        agent_run = create(:agent_run, :failed, project: project)

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.to change(OrchestrationDecision, :count).by(1)

        event = OrchestrationDecision.last
        expect(event.actor).to eq("manual_retry")
        expect(event.context["decision_status"]).to eq("applied")
        expect(event.outputs["new_agent_run_id"]).to eq(AgentRun.last.id)
      end

      it "rejects retrying an active run" do
        agent_run = create(:agent_run, :running, project: project)

        expect {
          post retry_project_agent_run_path(project, agent_run)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("Only finished runs can be retried")
      end

      it "does not allow retrying runs from other accounts" do
        other_account = create(:account)
        other_token = create(:github_token, :without_creator, account: other_account)
        other_project = create(:project, :without_creator, account: other_account, github_token: other_token)
        other_run = create(:agent_run, :failed, project: other_project)

        post retry_project_agent_run_path(other_project, other_run)

        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/:id/refresh_auth" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        agent_run = create(:agent_run, :auth_expired, project: project)
        post refresh_auth_project_agent_run_path(project, agent_run)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      # @spec LAYERED-VERIFY-011 @spec LAYERED-VERIFY-013
      it "does not use the auth-refresh retry path for layered-verification runs" do
        audit = create(:agent_run, :auth_expired, project: project, goal: "layered_verification_audit")
        repair = create(:agent_run, :auth_expired, project: project, goal: "layered_verification_repair", originating_audit_run: audit)

        [ audit, repair ].each do |run|
          expect {
            post refresh_auth_project_agent_run_path(project, run), params: { auth_token: "valid-token" }
          }.not_to change(AgentRun, :count)

          expect(response).to redirect_to(project_agent_run_path(project, run))
          follow_redirect!
          expect(response.body).to include("Layered-verification runs must be started again")
        end
      end

      it "redirects when run is not auth_expired" do
        agent_run = create(:agent_run, :failed, project: project)

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_code: "abc123" }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("Only runs with expired authentication")
      end

      it "redirects when auth token is blank" do
        agent_run = create(:agent_run, :auth_expired, project: project)

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_code: "  " }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("Please provide an authentication token")
      end

      it "creates a new queued run and marks original as retried on success" do
        agent_run = create(:agent_run, :auth_expired, project: project, agent_type: "claude_code")
        without_partial_double_verification { allow(AgentHarness).to receive(:refresh_auth) }

        expect {
          post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }
        }.to change(AgentRun, :count).by(1)

        new_run = AgentRun.last
        expect(new_run).to have_attributes(
          status: "queued",
          project: project,
          issue: agent_run.issue,
          agent_type: "claude_code",
          trigger_type: "manual"
        )
        expect(agent_run.reload.status).to eq("retried")
        expect(response).to redirect_to(project_agent_run_path(project, new_run))
        expect(OrchestrationDecision.last.actor).to eq("refresh_auth_retry")
        without_partial_double_verification { expect(AgentHarness).to have_received(:refresh_auth).with(:claude, token: "valid-token") }
      end

      # @spec MAINT-015
      it "preserves a maintenance run's resolved revision on refresh-auth retry" do
        agent_run = create(:agent_run, :auth_expired, project:, goal: "maintenance", issue: nil,
          custom_prompt: "Audit workflow A", maintenance_objective: "unnecessary_code",
          maintenance_guidance: "Audit workflow A", maintenance_pinned_revision: "main",
          base_commit_sha: "a" * 40)
        without_partial_double_verification { allow(AgentHarness).to receive(:refresh_auth) }

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }

        expect(AgentRun.last.base_commit_sha).to eq("a" * 40)
      end

      it "resets tdd_returned_to_test_review on refresh-auth retries" do
        agent_run = create(:agent_run, :auth_expired, :existing_pr, project: project,
          tdd_phase: "test_fixing",
          tdd_returned_to_test_review: true)
        without_partial_double_verification { allow(AgentHarness).to receive(:refresh_auth) }

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }

        expect(AgentRun.last.tdd_returned_to_test_review).to be(false)
      end

      it "carries the original run's review_depth_snapshot forward on refresh-auth retries" do # @spec REVIEW-DEPTH-006
        allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true)
        agent_run = create(:agent_run, :auth_expired, :review_goal, project: project, review_depth_snapshot: "thorough")
        project.update!(review_settings: {
          "enabled" => true,
          "methods" => { "paid_agent" => { "enabled" => true, "review_depth" => "focused" } }
        })
        without_partial_double_verification { allow(AgentHarness).to receive(:refresh_auth) }

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }

        expect(AgentRun.last.goal).to eq("review")
        expect(AgentRun.last.review_depth_snapshot).to eq("thorough")
      end

      # @spec RUNNER-FALLBACK-027
      it "preserves privacy and explicit placement on refresh-auth retries" do
        create_placement_ready_remote_host(project: project, identifier: "remote-host")
        codex = configure_codex_create_pr_default!(project)
        agent_run = create(:agent_run, :auth_expired, project: project, agent_type: "codex", runner: codex, auth_provider: "codex",
          external_metadata: { "zdr_required" => true, "requested_runner_id" => codex.id })
        without_partial_double_verification { allow(AgentHarness).to receive(:refresh_auth) }

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token", container_host: "remote-host" }

        expect(response).to redirect_to(project_agent_run_path(project, AgentRun.last))
        expect(AgentRun.last.container_host).to be_nil
        expect(AgentRun.last.external_metadata).to include(
          "zdr_required" => true, "requested_runner_id" => codex.id,
          "container_host_selection" => include("explicit_host" => "remote-host")
        )
      end

      it "binds refresh-auth retries to the current user" do
        agent_run = create(:agent_run, :auth_expired, project: project)
        without_partial_double_verification do
          allow(AgentHarness).to receive(:refresh_auth)
        end

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }

        expect(AgentRun.last.initiating_user).to eq(user)
      end

      it "still accepts the legacy auth_code parameter as a token" do
        agent_run = create(:agent_run, :auth_expired, project: project)
        without_partial_double_verification do
          allow(AgentHarness).to receive(:refresh_auth)
        end

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_code: "legacy-token" }

        without_partial_double_verification do
          expect(AgentHarness).to have_received(:refresh_auth).with(:claude, token: "legacy-token")
        end
      end

      it "enqueues ProcessRunQueueJob on success" do
        agent_run = create(:agent_run, :auth_expired, project: project)
        without_partial_double_verification do
          allow(AgentHarness).to receive(:refresh_auth)
        end

        expect {
          post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }
        }.to have_enqueued_job(ProcessRunQueueJob)
      end

      it "redirects with alert when auth_provider is missing" do
        agent_run = create(:agent_run, :auth_expired, project: project, auth_provider: nil)

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("Unable to determine authentication runner")
      end

      it "redirects with alert when refresh_auth is not supported" do
        agent_run = create(:agent_run, :auth_expired, project: project)
        allow(AgentHarness).to receive(:respond_to?).and_call_original
        allow(AgentHarness).to receive(:respond_to?).with(:refresh_auth).and_return(false)

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("Re-authentication is not supported")
      end

      it "redirects with alert when the runner does not support refresh_auth" do
        agent_run = create(:agent_run, :auth_expired, project: project, auth_provider: "codex")
        without_partial_double_verification do
          allow(AgentHarness).to receive(:refresh_auth)
            .and_raise(NotImplementedError, "Runner codex uses api_key auth and does not support credential refresh")
        end

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("Re-authentication is not supported for this runner")
      end

      it "redirects with alert on AgentHarness::AuthenticationError" do
        agent_run = create(:agent_run, :auth_expired, project: project)
        without_partial_double_verification do
          allow(AgentHarness).to receive(:refresh_auth)
            .and_raise(AgentHarness::AuthenticationError, "Invalid code")
        end

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "bad-token" }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("Re-authentication failed")
        expect(response.body).to include("Invalid code")
      end

      it "redirects with alert on AgentHarness::Error" do
        agent_run = create(:agent_run, :auth_expired, project: project)
        without_partial_double_verification do
          allow(AgentHarness).to receive(:refresh_auth)
            .and_raise(AgentHarness::Error, "Runner unavailable")
        end

        post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "some-token" }

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        follow_redirect!
        expect(response.body).to include("Re-authentication failed")
        expect(response.body).to include("Runner unavailable")
      end

      it "clears auto-generated prompt on refresh_auth retry" do
        agent_run = create(:agent_run, :auth_expired, :existing_pr, project: project, custom_prompt: "# Task\n\nStale prompt")
        create(:agent_run_phase, agent_run: agent_run, phase_key: "prepare_pr_prompt", phase_group: "prompt")
        without_partial_double_verification do
          allow(AgentHarness).to receive(:refresh_auth)
        end

        expect {
          post refresh_auth_project_agent_run_path(project, agent_run), params: { auth_token: "valid-token" }
        }.to change(AgentRun, :count).by(1)

        new_run = AgentRun.last
        expect(new_run.id).not_to eq(agent_run.id)
        expect(new_run.custom_prompt).to be_nil
      end

      it "does not allow refreshing runs from other accounts" do
        other_account = create(:account)
        other_token = create(:github_token, :without_creator, account: other_account)
        other_project = create(:project, :without_creator, account: other_account, github_token: other_token)
        other_run = create(:agent_run, :auth_expired, project: other_project)

        post refresh_auth_project_agent_run_path(other_project, other_run), params: { auth_code: "abc" }

        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /projects/:project_id/agent_runs/:id/grant_time_limit_recovery" do
    # @spec TIME-LIMIT-RECOVERY-001
    def create_time_limit_stop(issue:)
      create(:agent_run, :timeout, project:, issue:, goal: "create_pr", trigger_type: "manual",
        guardrail_violation_type: "time_limit")
    end

    context "when authenticated as the account owner" do
      before { sign_in user }

      it "grants one fresh attempt and redirects to the successor" do
        issue = create(:issue, project:)
        run = create_time_limit_stop(issue:)

        post grant_time_limit_recovery_project_agent_run_path(project, run)

        successor = TimeLimitRecoveryGrant.granted.sole.successor_agent_run
        expect(response).to redirect_to(project_agent_run_path(project, successor))
        expect(run.reload.status).to eq("retried")
      end

      it "does not grant when the run already pushed a commit" do
        issue = create(:issue, project:)
        run = create_time_limit_stop(issue:).tap { |r| r.update!(result_commit_sha: "a" * 40) }

        expect {
          post grant_time_limit_recovery_project_agent_run_path(project, run)
        }.not_to change(AgentRun, :count)

        expect(response).to redirect_to(project_agent_run_path(project, run))
        expect(flash[:alert]).to include("Recoverable work present")
      end

      it "does not evaluate a newer time-limit stop from an older run's page" do
        issue = create(:issue, project:)
        older_run = create_time_limit_stop(issue:).tap { |run| run.update!(result_commit_sha: "a" * 40) }
        create_time_limit_stop(issue:)

        post grant_time_limit_recovery_project_agent_run_path(project, older_run)

        expect(response).to redirect_to(project_agent_run_path(project, older_run))
        expect(flash[:alert]).to include("No time limit stop")
        expect(TimeLimitRecoveryGrant.granted.where(issue:)).to be_empty
      end

      it "reports an active-run conflict instead of raising" do
        issue = create(:issue, project:)
        run = create_time_limit_stop(issue:)
        allow(AgentRuns::GrantTimeLimitRecovery).to receive(:call).and_raise(ActiveRecord::RecordNotUnique)

        post grant_time_limit_recovery_project_agent_run_path(project, run)

        expect(response).to redirect_to(project_agent_run_path(project, run))
        expect(flash[:alert]).to eq("An agent run is already queued or in progress for this issue.")
      end

      it "requires an issue-attached run" do
        run = create(:agent_run, :timeout, project:, issue: nil, guardrail_violation_type: "time_limit",
          custom_prompt: "do the thing")

        post grant_time_limit_recovery_project_agent_run_path(project, run)

        expect(flash[:alert]).to include("requires an issue-attached run")
      end
    end

    context "when authenticated as a project member who is not the account owner" do
      it "refuses without creating a successor" do
        member = create(:user, :member, account: account)
        issue = create(:issue, project:)
        run = create_time_limit_stop(issue:)
        sign_in member

        expect {
          post grant_time_limit_recovery_project_agent_run_path(project, run)
        }.not_to change(AgentRun, :count)

        expect(flash[:alert]).to eq("You are not authorized to perform this action.")
        expect(TimeLimitRecoveryGrant.where(issue:).count).to eq(0)
      end
    end

    context "when not authenticated" do
      it "redirects to the sign in page" do
        issue = create(:issue, project:)
        run = create_time_limit_stop(issue:)

        post grant_time_limit_recovery_project_agent_run_path(project, run)

        expect(response).to redirect_to(new_user_session_path)
      end
    end
  end

  def create_opencode_runner_entry(user:, api_key:, name:, model:, **attrs)
    create(:llm_model, model_id: model, provider: "openrouter", tier: "mid") unless LlmModel.exists?(model_id: model)

    user.runners.create!(
      runner_key: "opencode",
      auth_type: "api_key",
      provider_api_key: api_key,
      name: name,
      enabled_for_agent_runs: true,
      config: { "opencode" => { "api_provider" => "openrouter", "model" => model } },
      **attrs
    )
  end

  def create_opencode_fallback_runner(user:, name:, model:)
    api_key = create(:provider_api_key, user: user, api_service_type: "openrouter")
    create_opencode_runner_entry(user: user, api_key: api_key, name: name, model: model)
  end

  def runner_attempt(runner, error_type, error_message)
    {
      "runner" => runner,
      "success" => false,
      "error_type" => error_type,
      "error_message" => error_message
    }
  end

  describe "POST /projects/:project_id/agent_runs/:id/diagnose_error" do
    context "when not authenticated" do
      it "redirects to the sign in page" do
        agent_run = create(:agent_run, :failed, project: project)
        post diagnose_error_project_agent_run_path(project, agent_run)
        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when authenticated" do
      before { sign_in user }

      it "enqueues a diagnosis job for a failed run" do
        agent_run = create(:agent_run, :failed, project: project)

        expect {
          post diagnose_error_project_agent_run_path(project, agent_run)
        }.to have_enqueued_job(DiagnoseErrorJob).with(agent_run.id)

        expect(agent_run.reload.diagnosis_status).to eq("in_progress")
        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
      end

      it "rejects diagnosis for a running run" do
        agent_run = create(:agent_run, :running, project: project)

        post diagnose_error_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:alert]).to include("Only finished runs")
      end

      it "rejects diagnosis for a run without errors" do
        agent_run = create(:agent_run, :completed, project: project)

        post diagnose_error_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:alert]).to include("Only runs with errors")
      end

      it "rejects diagnosis when already in progress" do
        agent_run = create(:agent_run, :failed, project: project, diagnosis_status: "in_progress")

        post diagnose_error_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:alert]).to include("already in progress")
      end

      it "rejects diagnosis when already completed" do
        agent_run = create(:agent_run, :failed, project: project, diagnosis_status: "completed")

        post diagnose_error_project_agent_run_path(project, agent_run)

        expect(response).to redirect_to(project_agent_run_path(project, agent_run))
        expect(flash[:notice]).to include("already been completed")
      end

      it "does not allow diagnosing runs from other accounts" do
        other_account = create(:account)
        other_token = create(:github_token, :without_creator, account: other_account)
        other_project = create(:project, :without_creator, account: other_account, github_token: other_token)
        other_run = create(:agent_run, :failed, project: other_project)

        post diagnose_error_project_agent_run_path(other_project, other_run)

        expect(response).to have_http_status(:not_found)
      end
    end
  end

  def parsed_html
    Nokogiri::HTML(response.body)
  end

  def goal_cell_for_run(document, run)
    cell_for_run(document, run, "Goal")
  end

  def row_for_run(document, run)
    row = document.at_css(%(tr##{ActionView::RecordIdentifier.dom_id(run)}))

    expect(row).to be_present
    row
  end

  def cell_for_run(document, run, header_text)
    row = row_for_run(document, run)
    index = column_index(document, header_text)

    expect(index).not_to be_nil, "Expected a '#{header_text}' header column in the table but none was found"

    cell = row.css("td")[index]

    expect(cell).to be_present
    cell
  end

  def goal_column_index(document)
    column_index(document, "Goal")
  end

  def column_index(document, header_text)
    document.css("table thead th").find_index { |header| header.text.squish == header_text }
  end

  def create_placement_ready_remote_host(project:, identifier:, required_infra_network_status: "ready")
    create(:docker_host, account: project.account,
      identifier: identifier, display_name: identifier.humanize,
      backend_type: "remote", fallback_eligible: true,
      readiness_status: "ready", image_status: "ready", required_network_status: "ready",
      required_infra_network_status: required_infra_network_status)
  end

  def configure_codex_create_pr_default!(project, auth_type: "subscription")
    owner = project.created_by
    codex = owner.runners.create!(
      runner_key: "codex",
      auth_type: auth_type,
      provider_api_key: auth_type == "api_key" ? create(:provider_api_key, user: owner, api_service_type: "openai") : nil,
      enabled_for_agent_runs: true,
      enabled_for_fallback: true
    )
    if auth_type == "subscription"
      create(:runner_credential, account: project.account, created_by: owner, runner_key: "codex",
        token: file_fixture("codex_auth_valid.json").read)
    end
    owner.settings.update!(default_agent_runners_by_goal: { "create_pr" => codex.routing_key })
    codex
  end
end
