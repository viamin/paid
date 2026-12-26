# frozen_string_literal: true

require "json"

module Tools
  class TriggerAgentRun < BaseTool
    authorize :run_agent?, ->(args) { project_for(args.fetch(:project_id)) }, policy_class: ProjectPolicy

    def self.tool_name = "trigger_agent_run"
    def self.write_operation? = true
    def self.auto_approve_eligible? = true

    def self.description
      "Start an agent run on a project. Pass issue_id to target an existing issue. To open a brand-new " \
        "GitHub issue, use goal=create_issue with custom_prompt instead of issue_id — custom_prompt tells " \
        "the agent what to investigate or implement; the agent writes the resulting issue title and body " \
        "from its own output. For review, issue_id must select a pull request. Requires explicit confirmation."
    end

    def self.available_to?(user:)
      run_agent_available_to?(user:)
    end

    # @spec CHAT-API-020
    def self.input_schema
      {
        type: "object",
        properties: {
          project_id: { type: "integer", description: "The project ID" },
          runner_id: { type: "integer", description: "An enabled runner owned by the project's effective owner" },
          selected_runner_only: { type: "boolean", description: "Use only runner_id for this run, without fallbacks", default: false },
          container_host: { type: "string", description: "Explicit Docker host identifier for this run" },
          issue_id: { type: "integer", description: "The issue ID. Omit when goal is create_issue and custom_prompt is provided instead." },
          goal: { type: "string", description: "Run goal", enum: triggerable_goals, default: "create_pr" },
          custom_prompt: { type: "string", description: "Description of the work for the agent to do. For goal=create_feature, pass the structured feature brief as a JSON object; when it includes problem_framing.selected_framing, set selected_framing_confirmed true only if the user confirmed that framing — it is stored verbatim and rendered as proposed unless confirmed." },
          prepared_review_image_id: { type: "integer", description: "Optional registered prepared dependency image for this confirmed PR review only." },
          plan_docs: {
            type: "array",
            description: "Named plan docs to weight the prompt (used by lid_planning). Each entry is an object with a 'name' key.",
            items: { type: "object", properties: { name: { type: "string" } }, required: %w[name] }
          },
          continuation_authorized: { type: "boolean", description: "Unchecked by default. Authorize only this work item's automatic continuation." },
          continuation_endpoint: { type: "string", enum: Automation::Phases::CONTINUATION_ENDPOINTS, description: "Applicable endpoint through Merge; it does not prevent independently enabled project automation." },
          continuation_notice_signature: { type: "string", description: "Signature from the effective-policy notice. A changed policy returns an updated notice for review." },
          confirmed: { type: "boolean", description: "Must be true to execute this write operation" }
        },
        required: %w[project_id confirmed]
      }
    end

    # @spec CHAT-API-020 LAYERED-VERIFY-012
    # @spec AUTOMATION-PHASES-004 @spec AUTOMATION-PHASES-005 @spec AUTOMATION-PHASES-010 @spec AUTOMATION-PHASES-011
    def perform(project_id:, confirmed: false, issue_id: nil, goal: "create_pr", custom_prompt: nil, plan_docs: [], continuation_authorized: false, continuation_endpoint: nil, continuation_notice_signature: nil, runner_id: nil, selected_runner_only: false, container_host: nil, prepared_review_image_id: nil)
      raise ArgumentError, "Confirmation required: set confirmed=true to trigger an agent run" unless confirmed
      raise ArgumentError, "Layered-verification runs must be started from their dedicated entry point" if layered_verification_goal?(goal)

      unless [ true, false ].include?(selected_runner_only)
        raise ArgumentError, "selected_runner_only must be a boolean"
      end

      project = project_for(project_id)
      raise ArgumentError, "runner_id is required for selected-only routing" if selected_runner_only && runner_id.nil?

      selected_runner = enabled_runner_for(project, runner_id) if runner_id
      issue = issue_id ? project.issues.find(issue_id) : nil
      if goal == "review"
        raise ArgumentError, "Select an existing pull request for review." unless issue&.is_pull_request?

        active_runs = project.agent_runs.where(status: AgentRun::DEDUP_BLOCKING_STATUSES)
        if active_runs.where(issue: issue).or(active_runs.where(source_pull_request_number: issue.github_number)).exists?
          raise ArgumentError, "An agent run is already queued or in progress for this issue"
        end
      end
      if prepared_review_image_id && goal != "review"
        raise ArgumentError, "Prepared dependency images require a PR review"
      end
      prepared_image = ReviewDependencyImages::Selection.for_review(project: project, image_id: prepared_review_image_id) if prepared_review_image_id
      plan = manual_start_plan(project:, goal:, continuation_authorized:, continuation_endpoint:)
      plan&.call
      return policy_review(plan) if plan && plan.policy_changed_since?(continuation_notice_signature)
      custom_prompt = custom_prompt&.strip.presence
      named_plan_docs = Array(plan_docs).filter_map do |doc|
        next unless doc.respond_to?(:[])

        name = doc["name"]
        { "name" => name.to_s } if name.present?
      end

      docs_only_planning = goal == "lid_planning" && named_plan_docs.any?
      raise ArgumentError, "issue_id or custom_prompt is required" if issue.nil? && custom_prompt.nil? && !docs_only_planning

      feature_brief = feature_brief_from(custom_prompt) if goal == "create_feature" && custom_prompt
      custom_prompt = nil if feature_brief

      runner_id, agent_type = if selected_runner
        AgentRuns::RunnerResolver.call(project: project, goal: goal, requested_runner_id: selected_runner.id)
      else
        AgentRuns::RunnerResolver.call(project: project, goal: goal)
      end
      if selected_runner && runner_id != selected_runner.id
        raise ArgumentError, "Selected runner is unavailable under the project's execution policy"
      end

      external_metadata = named_plan_docs.any? ? { "plan_docs" => named_plan_docs } : {}
      external_metadata["feature_brief"] = feature_brief if feature_brief
      external_metadata["runner_selection_mode"] = "selected_only" if selected_runner_only
      host_attributes = if container_host.present?
        Containers::ResolveHostForRun.call(project: project,
          runner: selected_runner || project.effective_owner.runners.find_by(id: runner_id),
          account: project.account, requested_container_host: container_host)
      else
        {}
      end
      external_metadata.merge!(host_attributes.delete(:external_metadata).to_h)
      external_metadata[ReviewDependencyImages::Selection::KEY] = prepared_image if prepared_image

      # @spec LABEL-CONTROL-007 — In ignored mode the MCP trigger marks the
      # targeted issue/PR as paid-activated, mirroring the controller path
      # so a chat-triggered run is indistinguishable from a UI-triggered one.
      Issues::ActivatePaid.call(project: project, issue: issue)

      run = ActiveRecord::Base.transaction do
        issue.lock! if issue # @spec MANUAL-RUN-RETRY-010
        run = AgentRun.create!(
          project: project,
          issue: issue,
          source_pull_request_number: (issue.github_number if goal == "review"),
          initiating_user: current_user,
          runner_id: runner_id,
          agent_type: agent_type,
          goal: goal,
          custom_prompt: custom_prompt,
          # @spec REVIEW-DEPTH-006 — snapshot the project's effective
          # review_depth preset at creation time so later project changes
          # cannot retroactively alter the run's review behavior.
          review_depth_snapshot: project.effective_review_depth,
          external_metadata: external_metadata,
          status: "queued",
          trigger_type: "manual",
          **host_attributes
        )
        plan&.build_grant(issue:) if plan&.continuation_selected
        run
      end

      ProcessRunQueueJob.perform_later

      {
        id: run.id,
        status: run.status,
        goal: run.goal,
        issue_id: run.issue_id,
        project_id: run.project_id,
        runner_id: run.runner_id,
        selected_runner_only: run.selected_runner_only?,
        container_host: run.container_host,
        created_at: run.created_at,
        # @spec AUTOMATION-PHASES-010 — selection_summary always names the
        # endpoint under review, even when no later phase is project-enabled,
        # so the MCP client can confirm what it submitted. #summary drops the
        # endpoint in the no-later-phase case.
        effective_policy_notice: plan&.notice&.selection_summary
      }
    rescue ActiveRecord::RecordNotUnique => e
      raise unless duplicate_active_run?(e)

      raise ArgumentError, "An agent run is already queued or in progress for this issue"
    rescue Automation::ManualStart::Plan::Error => e
      raise ArgumentError, e.message
    end

    private

    def enabled_runner_for(project, runner_id)
      owner = project.effective_owner
      runner = owner.runners.kept_only.find(runner_id)
      enabled = UserSetting.enabled_agent_runners(owner, identifiers: true)
      unless enabled.include?(runner.routing_key)
        raise ArgumentError, "Selected runner is not enabled for agent runs"
      end

      runner
    end

    def self.triggerable_goals
      AgentRun::TRIGGERABLE_GOALS
    end

    def layered_verification_goal?(goal)
      goal.in?(AgentRun::LAYERED_VERIFICATION_GOALS)
    end

    def project_for(project_id)
      @projects_by_id ||= {}
      @projects_by_id[project_id] ||= policy_scope(Project).find(project_id)
    end

    def duplicate_active_run?(error)
      message = error.cause&.message || error.message
      message.include?("idx_agent_runs_unique_active_issue") || message.include?("idx_agent_runs_unique_active_pr")
    end

    def manual_start_plan(project:, goal:, continuation_authorized:, continuation_endpoint:)
      return unless Automation::RolloutGuard.enabled?(project)

      phase = Automation::ManualStart::Plan.phase_for_goal(goal)
      return unless phase

      Automation::ManualStart::Plan.new(
        project:, user: current_user, phase:, goal:, endpoint: continuation_endpoint,
        continuation_selected: continuation_authorized
      )
    end

    # @spec AUTOMATION-PHASES-010 @spec AUTOMATION-PHASES-011 — the review
    # payload names the endpoint under review via selection_summary so the
    # client can verify the selection even when the current policy permits no
    # later phase.
    def policy_review(plan)
      {
        review_required: true,
        effective_policy_notice: plan.notice.selection_summary,
        continuation_notice_signature: plan.signature
      }
    end

    # @spec FEATURE-CREATION-007 — the parsed brief is stored verbatim
    # (stringified keys only), so a caller-supplied confirmation flag such as
    # problem_framing.selected_framing_confirmed survives to the prompt
    # builder, which owns the confirmed-vs-proposed label decision.
    def feature_brief_from(custom_prompt)
      parsed = JSON.parse(custom_prompt)
      return parsed.deep_stringify_keys if parsed.is_a?(Hash)

      text_brief(custom_prompt)
    rescue JSON::ParserError
      text_brief(custom_prompt)
    end

    def text_brief(custom_prompt)
      { "title" => custom_prompt.lines.first.to_s.strip.truncate(120), "problem" => custom_prompt }
    end
  end
end
