# frozen_string_literal: true

module Activities
  # Creates multiple GitHub issues from a decomposition plan, wiring up
  # dependency declarations between them using `Depends on #N` syntax.
  #
  # Issues are created in topological (dependency) order so that dependency
  # issue numbers are known when creating dependent issues. If the plan
  # references a parent tracking issue, its body is updated with a task
  # list linking all created sub-issues.
  #
  # IMPORTANT: This activity creates GitHub issues as a side effect and is
  # NOT idempotent. If a failure occurs after some issues have been created,
  # the error is raised as non-retryable to prevent duplicate issues.
  # Callers should use a no-retry policy (max_attempts: 1).
  #
  # Input:
  #   agent_run_id:         [Integer] The agent run that produced the plan
  #   tasks:                [Array<Hash>] Each with :index, :title, :body, :dependencies
  #   parent_issue_number:  [Integer, nil] GitHub number of the parent tracking issue
  #
  # Returns:
  #   Hash with :agent_run_id, :created_issues, :parent_issue_updated
  class CreateMultipleIssuesActivity < BaseActivity
    activity_name "CreateMultipleIssues"

    def execute(input)
      agent_run = AgentRun.find(input[:agent_run_id])
      return cached_result(agent_run) if agent_run.finished?

      tasks = validate_tasks!(input[:tasks])
      parent_issue_number = input[:parent_issue_number]
      plan_revision = derived_plan_revision(tasks, parent_issue_number, input[:plan_revision])

      project = agent_run.project
      client = project.client

      creation_order = topological_sort!(tasks)
      index_to_github_number = {}
      created_issues = []

      create_issues_with_partial_failure_guard(
        tasks, creation_order, index_to_github_number, created_issues,
        client, project, agent_run, parent_issue_number, plan_revision
      )

      parent_updated = false
      if parent_issue_number && created_issues.any?
        parent_updated = update_parent_issue(
          client, project, parent_issue_number, created_issues
        )
      end

      completed = complete_after_tree_verification!(
        agent_run,
        tasks: tasks,
        created_issues: created_issues,
        parent_issue_number: parent_issue_number,
        plan_revision: plan_revision,
        parent_issue_updated: parent_updated,
        client: client
      )

      ProcessRunQueueJob.perform_later if completed

      {
        agent_run_id: agent_run.id,
        created_issues: created_issues,
        parent_issue_updated: parent_updated
      }
    end

    private

    def create_issues_with_partial_failure_guard(
      tasks, creation_order, index_to_github_number, created_issues,
      client, project, agent_run, parent_issue_number, plan_revision
    )
      resolved = ProjectConventions::IssueDependencies.convention_value(project)

      creation_order.each_with_index do |task_index, step|
        task = tasks[task_index]
        heartbeat("creating_issue_#{step + 1}_of_#{creation_order.size}")

        title = task[:title].to_s.truncate(Llm::GenerateIssueTitle::MAX_TITLE_LENGTH)
        body = build_body(task, index_to_github_number, parent_issue_number, project: project, resolved: resolved)
        labels = build_labels(project, agent_run)

        gh_issue = client.create_issue(
          project.full_name,
          title: title,
          body: body,
          labels: labels
        )

        index_to_github_number[task_index] = gh_issue.number
        issue_record = sync_issue_record(project, gh_issue)

        created_issues << {
          index: task_index,
          github_number: gh_issue.number,
          github_issue_id: gh_issue.id,
          issue_id: issue_record&.id,
          title: title,
          issue_url: gh_issue.html_url
        }

        logger.info(
          message: "agent_execution.multi_issue_created",
          agent_run_id: agent_run.id,
          project_id: project.id,
          issue_number: gh_issue.number,
          step: "#{step + 1}/#{creation_order.size}"
        )
      end
    rescue Temporalio::Error::CanceledError
      raise
    rescue StandardError => e
      raise e if created_issues.empty?

      record_partial_filing(agent_run, tasks, created_issues, parent_issue_number, plan_revision)

      issue_numbers = created_issues.map { |i| "##{i[:github_number]}" }.join(", ")
      raise Temporalio::Error::ApplicationError.new(
        "Partial failure after creating #{created_issues.size}/#{creation_order.size} issues " \
        "(#{issue_numbers}): #{e.message}",
        created_issues,
        type: "MultiIssueCreationPartialFailure",
        non_retryable: true
      )
    end

    def validate_tasks!(tasks) # @spec DEPENDENCY-DECLARATIONS-014, DEPENDENCY-DECLARATIONS-016
      raise Temporalio::Error::ApplicationError.new(
        "tasks must be a non-empty Array", type: "InvalidInput", non_retryable: true
      ) unless tasks.is_a?(Array) && tasks.any?

      tasks.each_with_index do |task, i|
        raise Temporalio::Error::ApplicationError.new(
          "tasks[#{i}] must be a Hash", type: "InvalidInput", non_retryable: true
        ) unless task.is_a?(Hash)

        raise Temporalio::Error::ApplicationError.new(
          "tasks[#{i}] must have a non-blank title", type: "InvalidInput", non_retryable: true
        ) if task[:title].to_s.blank?

        Issues::DependencyBlock.call(task[:body].to_s.truncate(50_000), for_append: Array(task[:dependencies]).any?)
        ProjectConventions::IssueDependencies.task_milestones(task:)
      end

      tasks
    end

    def cached_result(agent_run)
      {
        agent_run_id: agent_run.id,
        created_issues: [],
        parent_issue_updated: false
      }
    end

    def build_body(task, index_to_github_number, parent_issue_number, project:, resolved: nil)
      parts = []
      parts << task[:body].to_s.truncate(50_000) if task[:body].present?

      if parent_issue_number
        parts << "Sub-issue of ##{parent_issue_number}"
      end

      dep_indices = Array(task[:dependencies])
      if dep_indices.any?
        resolved ||= ProjectConventions::IssueDependencies.convention_value(project)
        dep_lines = dep_indices.filter_map do |dep_index|
          gh_number = index_to_github_number[dep_index]
          ProjectConventions::IssueDependencies.task_dependency_line(
            project:, task:, index: dep_index, github_number: gh_number, resolved:
          ) if gh_number
        end

        if dep_lines.any?
          return ProjectConventions::IssueDependencies.append_lines(
            project:, lines: dep_lines, body: parts.join("\n\n"), resolved:
          )
        end
      end

      parts.join("\n\n")
    end

    def build_labels(project, agent_run)
      labels = []
      labels << project.automation_label_name if project.automation_on_label_enabled?
      labels << project.generated_label_name if project.auto_add_labels_enabled?
      priority_label = priority_label_for(agent_run)
      labels << priority_label if priority_label.present?
      labels
    end

    def priority_label_for(agent_run)
      return nil if agent_run.priority_tier.blank?

      agent_run.project.priority_label_for(agent_run.priority_tier)
    end

    def topological_sort!(tasks)
      task_count = tasks.size
      in_degree = Array.new(task_count, 0)
      adjacency = Array.new(task_count) { [] }

      tasks.each_with_index do |task, i|
        Array(task[:dependencies]).each do |dep|
          next unless dep >= 0 && dep < task_count

          adjacency[dep] << i
          in_degree[i] += 1
        end
      end

      queue = (0...task_count).select { |i| in_degree[i] == 0 }
      sorted = []

      until queue.empty?
        node = queue.shift
        sorted << node
        adjacency[node].each do |neighbor|
          in_degree[neighbor] -= 1
          queue << neighbor if in_degree[neighbor] == 0
        end
      end

      if sorted.size < task_count
        raise Temporalio::Error::ApplicationError.new(
          "Dependency cycle detected in task plan — cannot determine creation order",
          type: "InvalidInput",
          non_retryable: true
        )
      end

      sorted
    end

    def complete_agent_run!(agent_run, created_issues)
      return false if created_issues.empty?

      first = created_issues.first
      completed = agent_run.complete!(issue_url: first[:issue_url], issue_number: first[:github_number])

      agent_run.log!(
        "system",
        "Created #{created_issues.size} issues: #{created_issues.map { |i| "##{i[:github_number]}" }.join(', ')}"
      )

      completed
    end

    # A GitHub write is not evidence that planning is complete. For feature
    # planning, persist and verify the receipt before publishing the terminal
    # run result; a partial sync/link failure stays visible and retryable.
    # @spec ISSUE-TREE-001 @spec ISSUE-TREE-002
    def complete_after_tree_verification!(agent_run, tasks:, created_issues:, parent_issue_number:,
      plan_revision:, parent_issue_updated:, client:)
      feature_intent = feature_intent_for(agent_run)
      return complete_agent_run!(agent_run, created_issues) unless feature_intent

      receipt = FeatureIntents::IssueTreeReceipt.record(
        feature_intent: feature_intent,
        tasks: tasks,
        created_issues: created_issues,
        parent_issue_number: parent_issue_number,
        plan_revision: plan_revision,
        parent_issue_updated: parent_issue_updated,
        client: client
      )
      return complete_agent_run!(agent_run, created_issues) if receipt.complete?

      agent_run.log!("system", "Issue-tree receipt incomplete: #{receipt.unresolved.join('; ')}")
      false
    end

    def feature_intent_for(agent_run)
      return unless agent_run.issue

      FeatureIntent.linked_to_issue(agent_run.issue).first
    end

    # The parser supplies a revision through the workflow. Derive one here
    # only for older callers and direct activity invocations; same plan on
    # retry yields the same revision and a changed plan yields a different
    # one. @spec ISSUE-TREE-003
    def derived_plan_revision(tasks, parent_issue_number, supplied)
      return supplied if supplied.present?

      IdempotencyKey.compute("multi-issue-plan", parent_issue_number, canonical_tasks(tasks))
    end

    def canonical_tasks(tasks)
      Array(tasks).map do |task|
        task.to_h.symbolize_keys.slice(:index, :title, :body, :dependencies, :dependency_milestones).then do |sliced|
          deps = Array(sliced[:dependencies]).map(&:to_i)
          milestones = ProjectConventions::IssueDependencies.task_milestones(task: sliced)
          sliced.delete(:dependency_milestones)
          sliced[:dependency_milestones] = milestones if milestones.any?
          sliced.merge(dependencies: deps).sort.to_h
        end
      end.sort_by { |task| task[:index].to_i }
    end

    # Persist what was confirmed before the failure so retries and operators
    # retain the partial issue identities. We swallow errors here because the
    # caller is already re-raising the original creation failure; this must
    # never mask it. @spec ISSUE-TREE-003
    def record_partial_filing(agent_run, tasks, created_issues, parent_issue_number, plan_revision)
      feature_intent = feature_intent_for(agent_run)
      return unless feature_intent

      FeatureIntents::IssueTreeReceipt.record(
        feature_intent: feature_intent,
        tasks: tasks,
        created_issues: created_issues,
        parent_issue_number: parent_issue_number,
        plan_revision: plan_revision
      )
    rescue StandardError => e
      logger.warn(
        message: "agent_execution.partial_filing_receipt_failed",
        agent_run_id: agent_run.id,
        project_id: agent_run.project_id,
        error: e.message
      )
    end

    def update_parent_issue(client, project, parent_issue_number, created_issues)
      task_list = created_issues.map { |i| "- [ ] ##{i[:github_number]} — #{i[:title]}" }.join("\n")
      section = "\n\n## Sub-issues\n\n#{task_list}"

      current_issue = client.issue(project.full_name, parent_issue_number)
      current_body = current_issue.body.to_s

      updated_body = if current_body.include?("## Sub-issues")
        # Replace only the Sub-issues section, preserving any content after the next heading
        current_body.sub(/## Sub-issues\n.*?(?=\n## |\z)/m, "## Sub-issues\n\n#{task_list}")
      else
        current_body + section
      end

      client.update_issue(project.full_name, parent_issue_number, body: updated_body)

      logger.info(
        message: "agent_execution.parent_issue_updated",
        project_id: project.id,
        parent_issue_number: parent_issue_number,
        sub_issue_count: created_issues.size
      )

      true
    rescue StandardError => e
      logger.warn(
        message: "agent_execution.parent_issue_update_failed",
        project_id: project.id,
        parent_issue_number: parent_issue_number,
        error: e.message
      )
      false
    end

    def sync_issue_record(project, gh_issue)
      Issues::UpsertFromGithub.call(project: project, github_issue: gh_issue)
    rescue => e
      logger.warn(
        message: "agent_execution.sync_multi_issue_failed",
        project_id: project.id,
        issue_number: gh_issue.number,
        error: e.message
      )
      nil
    end
  end
end
