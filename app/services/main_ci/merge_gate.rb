# frozen_string_literal: true

module MainCi
  # This gate adds a technical stop; callers retain their normal review gates.
  # @spec MAIN-CI-002 MAIN-CI-005 MAIN-CI-006 MAIN-CI-008
  module MergeGate
    module_function

    def blocked?(issue)
      project = issue.project
      policy = Policy.current(project)
      return true unless policy.valid?
      return false unless policy.enabled?

      state = MainCiState.uncached { MainCiState.includes(:repair_run).find_by(project: project) }
      return true unless state
      return false unless state.blocked?

      !repair?(state, issue.github_number, state.repair_run&.result_commit_sha)
    end

    # Request-local display evidence; final merge authorization never consumes it.
    # @spec MAIN-CI-008 OPERATOR-INBOX-002K
    def blocked_issue_ids(issues)
      return [] if issues.empty?

      projects = Project.uncached do
        Project.where(id: issues.map(&:project_id)).select(:id, :account_id, :owner, :repo, :review_settings).index_by(&:id)
      end
      enabled_ids = projects.values.select { |project| Policy.new(project).enabled? }.map(&:id)
      states = MainCiState.uncached do
        MainCiState.where(project_id: enabled_ids).includes(:repair_run).index_by(&:project_id)
      end
      issues.filter_map do |issue|
        project = projects[issue.project_id]
        identity_matches = project && %i[account_id owner repo].all? do |attribute|
          project.public_send(attribute) == issue.project.public_send(attribute)
        end
        next issue.id unless identity_matches && project.review_settings.is_a?(Hash)

        policy = Policy.new(project)
        next issue.id unless policy.valid?
        next unless policy.enabled?

        state = states[project.id]
        issue.id if !state || (state.blocked? && !repair?(state, issue.github_number, state.repair_run&.result_commit_sha))
      end
    end

    def allowed?(**options)
      denial_reason(**options).nil?
    end

    def denial_reason(project:, number:, head_sha:, client:, context: nil)
      policy = Policy.current(project)
      return "Project identity or recovery configuration could not be verified" unless policy.valid?

      scope = ExecutionScope.read(project: project, number: number, head_sha: head_sha, client: client, context: context)
      return "Could not verify the current PR test scope or default-branch test policy" unless scope
      unless policy.enabled?
        return unless scope[:scope] == "selected"

        return manual_denial(project, number, client, scope)
      end

      "Required main CI recovery blocks this merge" unless recovery_allowed?(project, number, head_sha, client, policy, scope)
    rescue GithubClient::Error, JSON::ParserError, KeyError, TypeError, ArgumentError
      "Could not verify current main CI evidence or PR references"
    end

    def recovery_allowed?(project, number, head_sha, client, policy, scope)
      selected = scope[:scope] == "selected"
      return false if selected && !policy.executor_available?
      return false if selected && (scope.fetch(:required_workflows) - policy.workflows).any?

      state = MainCiState.uncached { MainCiState.includes(:repair_run).find_by(project: project) }
      return false unless state
      unless state.blocked?
        snapshot = Snapshot.new(project: project, client: client, policy: policy)
        healthy = snapshot.head[:sha] == state.verified_sha && snapshot.green? &&
          client.default_branch_head(project.full_name) == snapshot.head
        return false unless healthy
        context = client.pull_request_ci_context(project.full_name, number)
        return false unless ExecutionScope.valid_context?(context, head_sha:) &&
          context[:default_branch] == snapshot.head[:branch] && context[:default_sha] == snapshot.head[:sha]
        return true unless selected

        return scope[:base_sha] == snapshot.head[:sha] && context[:base_ref] == snapshot.head[:branch]
      end
      return false if selected
      return false unless repair?(state, number, head_sha)

      verification = Snapshot.new(project: project, client: client, event: "pull_request", sha: head_sha, policy: policy)
      return false unless verification.green?

      context = client.pull_request_ci_context(project.full_name, number)
      ExecutionScope.valid_context?(context, head_sha:) && context[:base_ref] == verification.head[:branch] &&
        context[:default_branch] == verification.head[:branch]
    end

    # @spec MAIN-CI-012
    def manual_denial(project, number, client, scope)
      return "Selected tests require a valid policy authorizing manual auto-merge or a full PR run" unless scope[:manual_policy]

      refs = scope.fetch(:context)
      return "Selected tests require a PR targeting the default branch" unless refs[:default_branch] == refs[:base_ref]

      # Use the same uncached refs for both push queries and recheck them before the write.
      head = { branch: refs[:default_branch], sha: refs[:default_sha] }
      snapshot = Snapshot.new(project: project, client: client, head: head)
      unless full_main_verified?(snapshot, client, project.full_name, scope[:manual_policy])
        return "Selected tests require successful full push verification on the current default branch"
      end
      return "Could not verify the tested base against the default branch. Rerun PR CI" unless compatible_base?(project, client, scope, head)

      "PR or default branch changed during verification" unless client.pull_request_ci_context(project.full_name, number) == refs
    end

    def compatible_base?(project, client, scope, head)
      base = scope.fetch(:base_sha)
      tip = head.fetch(:sha)
      return true if base == tip

      repo = project.full_name
      comparison = client.compare(repo, base, tip)
      return false unless comparison&.status == "ahead" && comparison.merge_base_commit&.sha == base
      return false unless ExecutionScope.current_policy(client, repo, base) == scope[:manual_policy].data

      snapshot = Snapshot.new(project: project, client: client, head: head, sha: base)
      full_main_verified?(snapshot, client, repo, scope[:manual_policy])
    end

    def full_main_verified?(snapshot, client, repo, policy)
      runs = snapshot.green_runs(workflows: policy.workflows.keys)
      runs&.all? do |run|
        ExecutionScope.full_push_verified?(client, repo, run, policy.workflows.fetch(run[:path]))
      end
    end

    def repair?(state, number, head_sha)
      run = state.repair_run
      state.episode_key.present? && run && run.external_metadata["main_ci_episode"] == state.episode_key &&
        run.pull_request_number == number && head_sha.present? && run.result_commit_sha == head_sha
    end
  end
end
