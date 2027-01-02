# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

RSpec.describe Activities::QueueAgentRunActivity do
  include ActiveJob::TestHelper

  let(:activity) { described_class.new }
  let(:user) { create(:user, :with_default_runner) }
  let(:project) { create(:project, account: user.account, created_by: user) }
  let(:issue) { create(:issue, project: project) }

  describe "#execute" do
    around do |example|
      original_adapter = ActiveJob::Base.queue_adapter
      original_process_run_queue_adapter = ProcessRunQueueJob.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      ProcessRunQueueJob.queue_adapter = ActiveJob::Base.queue_adapter
      clear_enqueued_jobs
      clear_performed_jobs
      example.run
    ensure
      clear_enqueued_jobs
      clear_performed_jobs
      ProcessRunQueueJob.queue_adapter = original_process_run_queue_adapter
      ActiveJob::Base.queue_adapter = original_adapter
    end

    it "blocks repeat automatic replacements and links one Inbox entry to the original result" do # @spec AGENT-RETRY-020
      producer = create(:agent_run, :failed, project:, issue:, goal: "create_pr", result_commit_sha: "a" * 40)
      input = { project_id: project.id, issue_id: issue.id, goal: "create_pr" }
      2.times do
        expect(activity.execute(input)).to include(queued: false, skipped: true, reason: "implementation_work_produced")
      end
      expect(issue.agent_runs).to contain_exactly(producer)
      notification = Notification.active.blocking.find_by!(subject: producer)
      expect(notification.action_url).to eq(Rails.application.routes.url_helpers.project_agent_run_path(project, producer))
      producer.retry!
      expect(notification.reload.resolved_at).to be_present
    end

    # @spec AUTO-MERGE-019
    it "recognizes a retry of its own admission after the run has completed" do
      first = instance_double(Temporalio::Activity::Info, workflow_run_id: "workflow", activity_id: "17", attempt: 1)
      retry_info = instance_double(Temporalio::Activity::Info, workflow_run_id: "workflow", activity_id: "17", attempt: 2)
      context = instance_double(Temporalio::Activity::Context, info: first)
      allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(context)
      input = { project_id: project.id, issue_id: issue.id, source_pull_request_number: 42, goal: "create_pr" }

      result = activity.execute(input)
      AgentRun.find(result.fetch(:agent_run_id)).update!(status: "completed")
      allow(context).to receive(:info).and_return(retry_info)

      expect(activity.execute(input)).to include(agent_run_id: result[:agent_run_id], queued: false, same_admission: true)
      expect(project.agent_runs.count).to eq(1)
    end

    # @spec AUTO-MERGE-025
    it "persists CI evidence and refuses a third unchanged repair across activity instances and duplicate delivery" do
      pr = create(:issue, :pull_request, project:, github_number: 42, last_scanned_head_sha: "a" * 40, parent_issue: issue)
      evidence = Ci::RepairEvidence.call([ { name: "RSpec", conclusion: "failure", app_slug: "github-actions" } ])
      input = { project_id: project.id, issue_id: pr.id, source_pull_request_number: 42,
                goal: "create_pr", focus: "ci_fix", focus_evidence: { ci_repair_evidence: evidence, ci_repair_check_runs: [ { id: 7, run_attempt: 2 } ] } }
      2.times do
        result = described_class.new.execute(input)
        run = AgentRun.find(result.fetch(:agent_run_id))
        expect(run.external_metadata).to include("ci_repair_evidence" => evidence, "ci_repair_check_runs" => [ { "id" => 7, "run_attempt" => 2 } ])
        expect(described_class.new.execute(input)).to include(duplicate: true, agent_run_id: run.id)
        run.update!(status: "no_output", error_message: "no_changes", completed_at: Time.current)
      end
      2.times do
        expect(described_class.new.execute(input)).to include(queued: false, reason: "repeated_repair_failure")
      end
      expect(project.agent_runs.count).to eq(2)
      expect(PullRequests::TechnicalMergeBlockers.blocked?(pr.reload)).to be(true)

      pr.update!(operational_failure_reset_at: Time.current)
      expect(described_class.new.execute(input)).to include(queued: true)
      expect(PullRequests::TechnicalMergeBlockers.entries(pr.reload)).to be_empty
    end

    # @spec FOCUSED-RUN-023
    it "persists the head-bound verification packet for the existing repair agent" do
      pr = create(:issue, :pull_request, project:, github_number: 42, last_scanned_head_sha: "a" * 40, parent_issue: issue)
      input = { project_id: project.id, issue_id: pr.id, source_pull_request_number: 42, goal: "create_pr", focus: "ci_fix",
                focus_evidence: { ci_repair_head_sha: "a" * 40, ci_repair_verification_command: "bundle exec rspec spec/temporal",
                                  ci_repair_check_runs: [ { id: 39214, name: "RSpec", workflow_run_id: 39214, run_attempt: 1 } ],
                                  ci_repair_evidence: [ { "name" => "RSpec", "app_slug" => "github-actions", "conclusion" => "failure" } ] } }

      result = described_class.new.execute(input)
      run = AgentRun.find(result.fetch(:agent_run_id))

      expect(run.external_metadata).to include(
        "ci_repair_head_sha" => "a" * 40,
        "ci_repair_verification_command" => "bundle exec rspec spec/temporal",
        "ci_repair_check_runs" => [ { "id" => 39214, "name" => "RSpec", "workflow_run_id" => 39214, "run_attempt" => 1 } ]
      )
    end

    # @spec AUTO-MERGE-025
    it "admits changed CI evidence but rejects a stale head observation" do
      pr = create(:issue, :pull_request, project:, github_number: 42, last_scanned_head_sha: "a" * 40, parent_issue: issue)
      evidence = Ci::RepairEvidence.call([ { name: "RSpec", conclusion: "failure" } ])
      2.times do
        create(:agent_run, project:, issue: pr, source_pull_request_number: 42, goal: "create_pr", focus: "ci_fix",
          trigger_type: "automatic", status: "no_output", error_message: "no_changes", completed_at: Time.current,
          expected_remote_head_sha: pr.last_scanned_head_sha, external_metadata: { "ci_repair_evidence" => evidence })
      end
      input = { project_id: project.id, issue_id: pr.id, source_pull_request_number: 42, goal: "create_pr", focus: "ci_fix" }
      stale = { ci_repair_evidence: evidence, ci_repair_head_sha: "b" * 40 }
      expect(activity.execute(input.merge(focus_evidence: stale))).to include(queued: false, reason: "ci_repair_head_changed")
      changed = Ci::RepairEvidence.call([ { name: "RSpec", conclusion: "timed_out" } ])
      expect(activity.execute(input.merge(focus_evidence: { ci_repair_evidence: changed }))).to include(queued: true)
    end

    context "with simultaneous CI repair admissions" do
      self.use_transactional_tests = false

      after { project.account.destroy! }

      # @spec AUTO-MERGE-025
      it "refuses both contenders and records one technical stop" do
        pr = create(:issue, :pull_request, project:, github_number: 42, last_scanned_head_sha: "a" * 40, parent_issue: issue)
        evidence = Ci::RepairEvidence.call([ { name: "RSpec", conclusion: "failure" } ])
        2.times do
          create(:agent_run, project:, issue: pr, source_pull_request_number: 42, goal: "create_pr", focus: "ci_fix",
            trigger_type: "automatic", status: "no_output", error_message: "no_changes", completed_at: Time.current,
            expected_remote_head_sha: pr.last_scanned_head_sha, external_metadata: { "ci_repair_evidence" => evidence })
        end
        input = { project_id: project.id, issue_id: pr.id, source_pull_request_number: 42,
                  goal: "create_pr", focus: "ci_fix", focus_evidence: { ci_repair_evidence: evidence } }
        expect(concurrent_ci_admissions(input)).to all(include(queued: false, reason: "repeated_repair_failure"))
        expect(project.agent_runs.count).to eq(2)
        expect(PullRequests::TechnicalMergeBlockers.entries(pr.reload).size).to eq(1)
        expect(project.account.account_activity_events.where(action: "pull_request.technical_blocker_recorded").count).to eq(1)
      end

      def concurrent_ci_admissions(input)
        ready = Queue.new
        release = Queue.new
        workers = Array.new(2) do
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              ready << true
              release.pop
              described_class.new.execute(input)
            end
          end
        end
        2.times { ready.pop }
        2.times { release << true }
        workers.map(&:value)
      ensure
        workers&.each(&:join)
      end
    end

    it "rejects an issue from another project even within the same account" do
      other_project = create(:project, account: user.account)
      other_issue = create(:issue, project: other_project)
      result = activity.execute(project_id: project.id, issue_id: other_issue.id, goal: "create_pr")

      expect(result).to eq(queued: false, skipped: true, reason: "issue_project_mismatch")
      expect(project.agent_runs).to be_empty
    end

    it "retains the approval and test revision on a newly queued PR run" do # @spec TDD-PR-009
      approval = { approved_at: "2026-12-11T07:45:21Z", test_revision_sha: "approved-tests" }
      result = activity.execute(project_id: project.id, issue_id: issue.id, source_pull_request_number: 42,
        goal: "create_pr", focus_evidence: { tdd_approval: approval })
      expect(result[:queued]).to be(true)
      expect(AgentRun.find(result[:agent_run_id]).external_metadata["tdd_approval"]).to eq(approval.stringify_keys)
    end

    it "does not replace an active owner's approval snapshot on duplicate admission" do # @spec TDD-PR-009
      original = { "approved_at" => "2026-12-11T07:45:21Z", "test_revision_sha" => "approved-tests" }
      existing = create(:agent_run, project:, issue:, source_pull_request_number: 42, goal: "create_pr",
        status: "running", external_metadata: { "tdd_approval" => original })
      result = activity.execute(project_id: project.id, issue_id: issue.id, source_pull_request_number: 42,
        goal: "create_pr", focus_evidence: { tdd_approval: { approved_at: "later" } })
      expect(result).to include(duplicate: true, agent_run_id: existing.id)
      expect(existing.reload.external_metadata["tdd_approval"]).to eq(original)
    end

    it "claims one recovery for the same head and trusted thread versions" do # @spec FOCUSED-RUN-014
      pr = create(:issue, :pull_request, project:, github_number: 42, last_scanned_head_sha: "head")
      source = create(:agent_run, project:, issue: pr, source_pull_request_number: 42, goal: "create_pr",
        status: "no_output", error_message: "no_changes")
      ReviewThreads::FollowupAssessment.record!(source, status: "inconclusive", reason: "no_supported_resolution",
        head_sha: "head", thread_versions: { "thread" => "sha256:#{"a" * 64}" })
      recovery = ReviewThreads::FollowupAssessment
      evidence = recovery.recovery_evidence(source)
      input = { project_id: project.id, issue_id: pr.id, source_pull_request_number: 42,
        goal: "create_pr", focus: "review_feedback", focus_evidence: { recovery::RECOVERY_KEY => evidence } }

      result = activity.execute(input)
      expect(result[:queued]).to be(true)
      queued = AgentRun.find(result.fetch(:agent_run_id))
      expect(queued.external_metadata.fetch(recovery::RECOVERY_KEY)).to eq(evidence)
      queued.update!(status: "failed")

      expect(activity.execute(input)).to include(queued: false, reason: "review_feedback_recovery_unavailable")
    end

    context "with a technical acceptance snapshot" do # @spec AUTO-MERGE-012
      let(:pr_issue) { create(:issue, :pull_request, project:) }
      let(:acceptance_owner) { create(:issue, project:) }
      let(:acceptance_head) { "a" * 40 }
      let(:acceptance_entry) do
        PullRequests::TechnicalMergeBlockers.record!(issue: pr_issue, actor: user,
          key: "acceptance", head_sha: acceptance_head, reason: "Acceptance missing",
          owner_issue_id: acceptance_owner.id, release_condition: "Verify current acceptance")
      end
      let(:snapshot) do
        { "issue_id" => pr_issue.id, "pull_request_number" => pr_issue.github_number,
          "head_sha" => acceptance_head, "entries" => [ acceptance_entry ],
          "checks" => [ { "id" => 11, "name" => "CI", "status" => "completed", "conclusion" => "success" } ] }
      end
      let(:queue_input) do
        { project_id: project.id, issue_id: pr_issue.id, source_pull_request_number: pr_issue.github_number,
          goal: "create_pr", focus_evidence: { "technical_merge_blocker_followup" => snapshot } }
      end

      before do
        user.add_role(:owner, user.account)
        snapshot
        repository = instance_double(Automation::Providers::Github::RepositoryProvider)
        allow(Automation::Providers::Resolver).to receive(:repository_for).with(project).and_return(repository)
        allow(repository).to receive(:fetch_pull_request).and_return(Struct.new(:head_sha).new(acceptance_head))
      end

      it "retains exact acceptance work on the normal queued run" do
        result = activity.execute(queue_input)
        expect(result[:queued]).to be(true)
        expect(AgentRun.find(result[:agent_run_id]).external_metadata)
          .to include("technical_merge_blocker_followup" => snapshot)
        expect(pr_issue.reload.technical_merge_blockers).to eq([ acceptance_entry ])
      end

      it "rejects a snapshot whose blocker was replaced before queue admission" do
        pr_issue.update!(technical_merge_blockers: [])
        expect(activity.execute(queue_input)).to include(queued: false, reason: "technical_blocker_changed")
        expect(pr_issue.agent_runs).to be_empty
      end

      it "rejects a snapshot for an old remote head" do
        repository = Automation::Providers::Resolver.repository_for(project)
        allow(repository).to receive(:fetch_pull_request).and_return(Struct.new(:head_sha).new("b" * 40))
        expect(activity.execute(queue_input)).to include(queued: false, reason: "technical_blocker_changed")
        expect(pr_issue.agent_runs).to be_empty
      end

      [ Automation::Providers::RepositoryProvider::ProviderError, GithubClient::AuthenticationError ].each do |failure|
        it "defers #{failure.name} without preventing the next queue decision" do
          repository = Automation::Providers::Resolver.repository_for(project)
          allow(repository).to receive(:fetch_pull_request).and_raise(failure, "Provider unavailable")

          expect(activity.execute(queue_input))
            .to include(queued: false, skipped: true, reason: "technical_blocker_unavailable")
          expect(pr_issue.agent_runs).to be_empty
          expect(pr_issue.reload.technical_merge_blockers).to eq([ acceptance_entry ])
          expect(ProcessRunQueueJob).not_to have_been_enqueued
          expect(activity.execute(project_id: project.id, issue_id: issue.id)).to include(queued: true)
        end
      end

      it "does not turn an internal head-lookup bug into a provider deferral" do
        repository = Automation::Providers::Resolver.repository_for(project)
        allow(repository).to receive(:fetch_pull_request).and_raise(RuntimeError, "Programming fault")

        expect { activity.execute(queue_input) }.to raise_error(RuntimeError, "Programming fault")
        expect(pr_issue.agent_runs).to be_empty
      end
    end

    # @spec TEMPORAL-ORCHESTRATION-022
    it "creates an agent run with queued status and dispatches it immediately" do
      result = activity.execute(project_id: project.id, issue_id: issue.id)

      expect(result[:agent_run_id]).to be_present
      expect(result[:queued]).to be true
      expect(ProcessRunQueueJob).to have_been_enqueued

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.status).to eq("queued")
      expect(agent_run.project).to eq(project)
      expect(agent_run.issue).to eq(issue)
      expect(agent_run.agent_type).to eq("claude_code")
      expect(agent_run.runner).to be_nil
    end

    it "persists the TDD test-review purpose on a review run" do # @spec TDD-PR-008
      result = activity.execute(project_id: project.id, issue_id: issue.id,
        source_pull_request_number: 42, goal: "review", tdd_review_purpose: "test_contract")

      expect(AgentRun.find(result[:agent_run_id]).external_metadata)
        .to include("tdd_review_purpose" => "test_contract")
    end

    it "durably claims queued CI recovery across serialization and dependency fallback" do # @spec CONTAINER-RUNTIME-081
      issue, context = ci_recovery_fixture
      input = JSON.parse(JSON.generate(project_id: project.id, issue_id: issue.id,
        source_pull_request_number: 42, goal: "review", trigger_type: "automatic", ci_validation_context: context))

      result = activity.execute(input)
      expect(result).to include(queued: true)
      run = AgentRun.find(result.fetch(:agent_run_id))
      expect(run.external_metadata.fetch(Reviews::CurrentHeadCiRecovery::METADATA_KEY)).to eq(context)
      ReviewDependencyImages::AutomaticSelection.record_fallback!(run, reason: "compatible_image_unavailable")

      expect(run.reload.external_metadata.fetch(Reviews::CurrentHeadCiRecovery::METADATA_KEY)).to eq(context)
      expect(Reviews::CurrentHeadCiRecovery.claimed?(project:, pr_number: 42, context:)).to be(true)
      expect(Reviews::CurrentHeadCiRecovery.claimed?(project:, pr_number: 43, context:)).to be(false)

      # A delayed decision may arrive after the first review has completed.
      run.update!(status: "completed", completed_at: Time.current)
      expect { expect(activity.execute(input)).to include(queued: false, reason: "ci_validation_already_claimed") }
        .not_to change(AgentRun, :count)

      next_context = Reviews::CurrentHeadCiRecovery.context(
        checks: [ { id: 124, head_sha: "a" * 40, status: "completed", conclusion: "success" } ], head_sha: "a" * 40
      )
      expect(activity.execute(input.merge("ci_validation_context" => next_context))).to include(queued: true)
    end

    {
      "a newer scanned head" => :new_head,
      "a different pull request" => :different_pr,
      "a missing fingerprint" => :missing_fingerprint,
      "a forged fingerprint" => :forged_fingerprint,
      "malformed successful attempts" => :malformed_attempts,
      "an explicit nil context" => :nil_context,
      "an unavailable scanned head" => :missing_head
    }.each do |description, variant|
      it "rejects CI recovery with #{description} before admission" do # @spec CONTAINER-RUNTIME-081
        issue, context = ci_recovery_fixture
        number = 42
        case variant
        when :new_head then issue.update!(last_scanned_head_sha: "b" * 40)
        when :different_pr then number = 43
        when :missing_fingerprint then context.delete("fingerprint")
        when :forged_fingerprint then context["fingerprint"] = "0" * 64
        when :malformed_attempts then context["attempts"] = [ nil ]
        when :nil_context then context = nil
        when :missing_head then issue.update!(last_scanned_head_sha: nil)
        end

        expect do
          expect(activity.execute(project_id: project.id, issue_id: issue.id,
            source_pull_request_number: number, goal: "review", trigger_type: "automatic",
            ci_validation_context: context)).to include(queued: false, skipped: true,
              reason: "ci_validation_context_changed")
        end.not_to change(AgentRun, :count)
        expect(ProcessRunQueueJob).not_to have_been_enqueued
      end
    end

    # @spec TEMPORAL-ORCHESTRATION-022
    it "dispatches a committed run when a UI broadcast delivery fails" do
      broadcast_error = IOError.new("Redis unavailable")
      allow(Project).to receive(:find).with(project.id).and_return(project)
      allow(project).to receive(:broadcast_agent_runs_update).and_raise(broadcast_error)
      allow(Rails.logger).to receive(:error)

      result = activity.execute(project_id: project.id, issue_id: issue.id)

      expect(result).to include(queued: true)
      expect(AgentRun.find(result[:agent_run_id])).to have_attributes(status: "queued", project: project)
      expect(ProcessRunQueueJob).to have_been_enqueued
      expect(Rails.logger).to have_received(:error).with(hash_including(
        message: "agent_run.broadcast_failed",
        agent_run_id: result[:agent_run_id],
        project_id: project.id,
        error_class: "IOError"
      ))
    end

    # @spec TEMPORAL-ORCHESTRATION-022
    it "does not admit work while migrations are pending" do
      allow(ActiveRecord::Migration).to receive(:check_pending_migrations)
        .and_raise(ActiveRecord::PendingMigrationError.new("pending migration"))

      result = activity.execute(project_id: project.id, issue_id: issue.id)

      expect(result).to eq(queued: false, skipped: true, reason: "schema_not_ready")
      expect(AgentRun.where(project: project, issue: issue)).to be_empty
      expect(ProcessRunQueueJob).not_to have_been_enqueued
    end

    context "with multiple migration configurations" do
      self.use_transactional_tests = false

      # A replaced primary pool must not destroy RSpec's pinned fixture transaction.
      around do |example|
        ActiveRecord::Base.transaction(requires_new: true) do
          example.run
          raise ActiveRecord::Rollback
        end
      end

      # @spec TEMPORAL-ORCHESTRATION-012 TEMPORAL-ORCHESTRATION-022 POSTGRESQL-PERSISTENCE-006
      it "queues once without replacing the caller's connection, transaction, or tenant" do
        input = { project_id: project.id, issue_id: issue.id }
        stub_secondary_migration_database

        TenantContext.with(user.account) do
          before = admission_connection_state
          expect(before).to include(account_id: user.account_id.to_s, bypass: "false")
          expect(before[:transaction_depth]).to be_positive

          result = activity.execute(input)

          expect(admission_connection_state).to eq(before)
          expect(result).to include(queued: true)
          expect(AgentRun.where(project: project, issue: issue).pluck(:id)).to eq([ result[:agent_run_id] ])
          expect(ProcessRunQueueJob).to have_been_enqueued.exactly(:once)
          retry_result = activity.execute(input)
          expect(retry_result).to include(agent_run_id: result[:agent_run_id], queued: false, duplicate: true)
          expect(admission_connection_state).to eq(before)
          expect(ProcessRunQueueJob).to have_been_enqueued.exactly(:twice)
        end
      end

      # @spec TEMPORAL-ORCHESTRATION-022 POSTGRESQL-PERSISTENCE-006
      it "declines a pending secondary migration without losing the caller's tenant or transaction" do
        input = { project_id: project.id, issue_id: issue.id }
        Dir.mktmpdir("admission-pending-migration") do |directory|
          version = Time.current.utc.strftime("%Y%m%d%H%M%S")
          File.write(File.join(directory, "#{version}_pending_queue_admission.rb"), <<~RUBY)
            class PendingQueueAdmission < ActiveRecord::Migration[8.1]
              def change
              end
            end
          RUBY
          stub_secondary_migration_database(migrations_paths: [ directory ])

          TenantContext.with(user.account) do
            before = admission_connection_state
            result = activity.execute(input)

            expect(admission_connection_state).to eq(before)
            expect(result).to eq(queued: false, skipped: true, reason: "schema_not_ready")
            expect(AgentRun.where(project: project, issue: issue)).to be_empty
            expect(ProcessRunQueueJob).not_to have_been_enqueued
          end
        end
      end

      def stub_secondary_migration_database(migrations_paths: ActiveRecord::Migrator.migrations_paths)
        primary = ActiveRecord::Base.connection_db_config
        secondary = ActiveRecord::DatabaseConfigurations::HashConfig.new(
          Rails.env,
          "admission_secondary",
          primary.configuration_hash.merge(application_name: "paid_admission_readiness", migrations_paths: migrations_paths)
        )
        configurations = ActiveRecord::Base.configurations
        allow(configurations).to receive(:configs_for).and_call_original
        allow(configurations).to receive(:configs_for).with(env_name: Rails.env).and_return([ primary, secondary ])
        allow(configurations).to receive(:configs_for).with(env_name: Rails.env, name: nil).and_return([ primary, secondary ])
      end

      def admission_connection_state
        connection = ActiveRecord::Base.connection
        {
          backend_pid: connection.raw_connection.backend_pid,
          transaction_depth: connection.open_transactions,
          account_id: connection.select_value("SELECT current_setting('paid.current_account_id', true)"),
          bypass: connection.select_value("SELECT current_setting('paid.bypass_tenant_rls', true)")
        }
      end
    end

    it "accepts a custom agent_type" do
      result = activity.execute(project_id: project.id, issue_id: issue.id, agent_type: "gemini")

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.agent_type).to eq("gemini")
      expect(agent_run.runner_id).to be_nil
    end

    it "accepts copilot when a requested agent_type is container executable" do
      result = activity.execute(project_id: project.id, issue_id: issue.id, agent_type: "copilot")

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner_id).to be_nil
      expect(agent_run.agent_type).to eq("copilot")
    end

    it "derives agent_type from runner_id when only a runner is supplied" do
      codex_runner = user.runners.find_or_create_by!(runner_key: "codex", auth_type: "subscription")

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: codex_runner.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to eq(codex_runner)
      expect(agent_run.agent_type).to eq("codex")
    end

    it "accepts copilot when a requested runner_id is container executable" do
      copilot_runner = user.runners.find_or_create_by!(runner_key: "copilot", auth_type: "subscription")

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: copilot_runner.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to eq(copilot_runner)
      expect(agent_run.agent_type).to eq("copilot")
    end

    it "falls back to the runnable default when a requested runner is treated as non-executable" do
      copilot_runner = user.runners.find_or_create_by!(runner_key: "copilot", auth_type: "subscription")
      allow(RunnerSupport).to receive(:container_executable_runner_key?).and_call_original
      allow(RunnerSupport).to receive(:container_executable_runner_key?).with("copilot").and_return(false)

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: copilot_runner.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to eq(user.runners.find_by!(runner_key: "claude"))
      expect(agent_run.agent_type).to eq("claude_code")
    end

    # @spec RUNNER-FALLBACK-027
    it "queues automatic work without a tentative primary runner" do
      codex_runner = user.runners.find_or_create_by!(runner_key: "codex", auth_type: "subscription")
      user.settings.update!(default_agent_runner: codex_runner.routing_key)

      result = activity.execute(project_id: project.id, issue_id: issue.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to be_nil
      expect(agent_run.agent_type).to eq("codex")
      expect(agent_run.orchestration_decisions.where(decision_type: "select_agent")).to be_empty
    end

    it "records a runner selection decision for an explicit runner" do
      codex_runner = user.runners.find_or_create_by!(runner_key: "codex", auth_type: "subscription")
      user.settings.update!(default_agent_runner: codex_runner.routing_key)

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: codex_runner.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      decision = agent_run.orchestration_decisions.where(decision_type: "select_agent").find_by(actor: "requested_provider")

      expect(decision).to be_present
      expect(decision.context["decision_status"]).to eq("applied")
      expect(decision.outputs).to include(
        "outcome" => "selected",
        "selection" => include(
          "runner_id" => codex_runner.id,
          "provider_key" => "codex",
          "agent_type" => "codex"
        )
      )
      expect(decision.inputs.dig("policy_constraints", "default_agent_runner")).to eq(codex_runner.routing_key)
    end

    # @spec RUNNER-PROVISIONING-002
    it "defers the tenant API key runner assignment until dispatch" do
      api_key = create(:provider_api_key, user: user, api_service_type: "anthropic")
      create(:tenant_setting, account: user.account,
        provider_preferences: { "api_key_ids" => { "anthropic" => api_key.id.to_s } })

      result = nil
      expect { result = activity.execute(project_id: project.id, issue_id: issue.id) }.not_to change(Runner, :count)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to be_nil
      expect(agent_run.agent_type).to eq("claude_code")
    end

    it "keeps the goal-specific family for a queued review" do
      codex_runner = user.runners.find_or_create_by!(runner_key: "codex", auth_type: "subscription")
      user.settings.update!(default_agent_runners_by_goal: { "review" => codex_runner.routing_key })

      result = activity.execute(project_id: project.id, source_pull_request_number: 42, goal: "review")

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to be_nil
      expect(agent_run.agent_type).to eq("codex")
    end

    it "stores custom_prompt and source_pull_request_number" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        custom_prompt: "Fix the bug",
        source_pull_request_number: 42
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.custom_prompt).to eq("Fix the bug")
      expect(agent_run.source_pull_request_number).to eq(42)
    end

    it "stores the goal parameter on the created agent run" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        source_pull_request_number: 42,
        goal: "review"
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.goal).to eq("review")
    end

    # @spec ISSUE-ENHANCEMENT-011
    it "consumes an enhancement round when a new automatic run is queued" do
      expect {
        activity.execute(project_id: project.id, issue_id: issue.id, goal: "enhance_issue")
      }.to change { issue.reload.enhance_issue_rounds }.from(0).to(1)
    end

    # @spec ISSUE-ENHANCEMENT-011
    it "does not consume an enhancement round for a manual run" do
      expect {
        activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          goal: "enhance_issue",
          trigger_type: "manual"
        )
      }.not_to change { issue.reload.enhance_issue_rounds }
    end

    it "does not enqueue an automatic enhancement run for an effective skip-label hold" do # @spec ISSUE-ENHANCEMENT-018 LABEL-CONTROL-008
      project.update!(auto_pick_skip_labels: [ "operator-hold" ])
      issue.update!(labels: [ "operator-hold" ])

      result = activity.execute(project_id: project.id, issue_id: issue.id, goal: "enhance_issue")

      expect(result).to include(queued: false, skipped: true, reason: "effective_skip_label_hold")
      expect(AgentRun.where(project: project, issue: issue, goal: "enhance_issue")).to be_empty
    end

    it "does not enqueue an automatic enhancement run for an ignored-mode local exclusion" do # @spec ISSUE-ENHANCEMENT-018 LABEL-CONTROL-008
      project.update!(label_integration_mode: "ignored")
      issue.update!(auto_pick_excluded_reason: "Operator hold")

      result = activity.execute(project_id: project.id, issue_id: issue.id, goal: "enhance_issue")

      expect(result).to include(queued: false, skipped: true, reason: "effective_skip_label_hold")
      expect(AgentRun.where(project: project, issue: issue, goal: "enhance_issue")).to be_empty
    end

    it "allows a manual enhancement run despite an effective skip-label hold" do # @spec ISSUE-ENHANCEMENT-018
      project.update!(auto_pick_skip_labels: [ "operator-hold" ])
      issue.update!(labels: [ "operator-hold" ])

      result = activity.execute(project_id: project.id, issue_id: issue.id, goal: "enhance_issue", trigger_type: "manual")

      expect(result[:queued]).to be true
    end

    # @spec ISSUE-ENHANCEMENT-011
    it "parks the issue instead of queueing past the automatic enhancement limit" do
      issue.update!(
        paid_state: "needs_input",
        enhance_issue_rounds: project.max_enhance_issue_reevaluation_rounds,
        needs_input_questions: [ "Which behavior should Paid implement?" ]
      )
      comments_url = %r{https://api.github.com/repos/#{project.full_name}/issues/#{issue.github_number}/comments}
      stub_request(:get, comments_url).to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
      stub_request(:post, comments_url).to_return(status: 201, body: "{}", headers: { "Content-Type" => "application/json" })

      result = activity.execute(project_id: project.id, issue_id: issue.id, goal: "enhance_issue")

      expect(result).to include(queued: false, skipped: true, reason: "enhancement_round_limit")
      expect(issue.reload.paid_state).to eq("manual_review")
      # The queue-time stop can fire while the issue still has the latest
      # round's questions stored; they are the manual_review lane's
      # answerable surface, so the stop must preserve them (#3905).
      expect(issue.needs_input_questions).to eq([ "Which behavior should Paid implement?" ])
      expect(AgentRun.where(project: project, issue: issue, goal: "enhance_issue")).to be_empty
      expect(WebMock).to have_requested(:post, comments_url).once
    end

    it "persists an explicit tdd_phase override for refactor follow-up runs" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        source_pull_request_number: 42,
        goal: "create_pr",
        tdd_phase: "refactor"
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.tdd_phase).to eq("refactor")
    end

    it "inherits manual priority from the latest unsuccessful PR run" do
      create(:agent_run, :timeout,
        project: project,
        issue: issue,
        source_pull_request_number: 42,
        goal: "create_pr",
        trigger_type: "manual",
        completed_at: 5.minutes.ago)

      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        source_pull_request_number: 42,
        goal: "create_pr",
        initiating_user_id: user.id
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.trigger_type).to eq("manual")
      expect(agent_run.initiating_user).to eq(user)
      expect(agent_run.external_metadata["automatic_authorization"]).to be true
    end

    it "does not inherit manual priority for review runs" do
      create(:agent_run, :timeout,
        project: project,
        source_pull_request_number: 42,
        goal: "review",
        trigger_type: "manual",
        completed_at: 5.minutes.ago)

      result = activity.execute(
        project_id: project.id,
        source_pull_request_number: 42,
        goal: "review"
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.trigger_type).to eq("automatic")
    end

    it "does not inherit manual priority from a successful PR run" do
      create(:agent_run, :completed,
        project: project,
        issue: issue,
        source_pull_request_number: 42,
        goal: "create_pr",
        trigger_type: "manual",
        completed_at: 5.minutes.ago)

      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        source_pull_request_number: 42,
        goal: "create_pr"
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.trigger_type).to eq("automatic")
    end

    it "stores the focus parameter on the created agent run" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        focus: "review_feedback"
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.focus).to eq("review_feedback")
    end

    describe "review_depth_snapshot" do # @spec REVIEW-DEPTH-006
      it "snapshots the project's review_depth preset onto a review run" do
        project.update!(review_settings: {
          "methods" => { "paid_agent" => { "review_depth" => "thorough" } }
        })

        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          goal: "review"
        )

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.review_depth_snapshot).to eq("thorough")
      end

      it "snapshots balanced as the default preset when the project has none" do
        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          goal: "review"
        )

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.review_depth_snapshot).to eq("balanced")
      end

      it "freezes the snapshot when the project preset changes after the run is created" do
        project.update!(review_settings: {
          "methods" => { "paid_agent" => { "review_depth" => "focused" } }
        })

        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          goal: "review"
        )
        agent_run = AgentRun.find(result[:agent_run_id])

        project.update!(review_settings: {
          "methods" => { "paid_agent" => { "review_depth" => "thorough" } }
        })

        expect(agent_run.reload.review_depth_snapshot).to eq("focused")
      end
    end

    it "defaults goal to create_pr when not specified" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.goal).to eq("create_pr")
    end

    it "uses the tenant default goal when goal is not specified" do
      create(:tenant_setting, account: user.account, agent_settings: { "default_goal" => "review" })

      result = activity.execute(
        project_id: project.id,
        source_pull_request_number: 42
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.goal).to eq("review")
    end

    it "persists draft review round tracking metadata" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        count_toward_draft_review_round: true,
        expected_draft_review_count: 2
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.count_toward_draft_review_round).to be(true)
      expect(agent_run.expected_draft_review_count).to eq(2)
    end

    it "requires expected_draft_review_count when tracking draft review rounds" do
      expect {
        activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          count_toward_draft_review_round: true
        )
      }.to raise_error(ActiveRecord::RecordInvalid, /expected draft review count/i)
    end

    it "works without an issue" do
      result = activity.execute(
        project_id: project.id,
        custom_prompt: "Do something"
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.issue).to be_nil
      expect(agent_run.custom_prompt).to eq("Do something")
    end

    it "skips create_pr runs for untrusted issues" do
      untrusted_issue = create(:issue, project: project, github_creator_login: "dependabot[bot]")

      result = activity.execute(project_id: project.id, issue_id: untrusted_issue.id, goal: "create_pr")

      expect(result).to eq(queued: false, skipped: true, reason: "untrusted_issue")
      expect(AgentRun.where(project: project, issue: untrusted_issue)).to be_empty
      expect(ProcessRunQueueJob).not_to have_been_enqueued
    end

    it "allows create_pr follow-up runs on untrusted PRs (source_pull_request_number set)" do
      untrusted_pr = create(:issue, project: project, is_pull_request: true,
        github_creator_login: "dependabot[bot]")

      result = activity.execute(
        project_id: project.id,
        issue_id: untrusted_pr.id,
        source_pull_request_number: untrusted_pr.github_number,
        goal: "create_pr",
        focus: "merge_conflict"
      )

      expect(result[:queued]).to be true
      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.source_pull_request_number).to eq(untrusted_pr.github_number)
      expect(agent_run.focus).to eq("merge_conflict")
      expect(ProcessRunQueueJob).to have_been_enqueued
    end

    context "when insertion violates a unique constraint" do
      before do
        # Force a real PostgreSQL constraint failure without changing sequences
        # or mocking the application persistence path.
        existing = create(:agent_run, :completed, project: project, issue: issue)
        allow(SecureRandom).to receive(:hex).and_call_original
        allow(SecureRandom).to receive(:hex).with(32).and_return(existing.proxy_token)
      end

      # @spec TEMPORAL-ORCHESTRATION-012
      it "preserves the uniqueness error and leaves the caller's transaction usable" do
        expect {
          activity.execute(project_id: project.id, issue_id: issue.id,
            source_pull_request_number: 42, goal: "review")
        }.to raise_error(ActiveRecord::RecordNotUnique, /index_agent_runs_on_proxy_token/)

        expect(project.agent_runs.count).to eq(1)
        expect(ProcessRunQueueJob).not_to have_been_enqueued
      end

      # @spec TEMPORAL-ORCHESTRATION-012
      it "rolls back enhancement-round accounting when insertion fails" do
        expect {
          activity.execute(project_id: project.id, issue_id: issue.id, goal: "enhance_issue")
        }.to raise_error(ActiveRecord::RecordNotUnique, /index_agent_runs_on_proxy_token/)

        expect(issue.reload.enhance_issue_rounds).to eq(0)
        expect(project.agent_runs.count).to eq(1)
        expect(ProcessRunQueueJob).not_to have_been_enqueued
      end
    end

    context "when a duplicate run exists" do
      # @spec TEMPORAL-ORCHESTRATION-012
      it "does not match the same PR number in another project in the account" do
        other_project = create(:project, account: user.account, created_by: user)
        existing = create(:agent_run, :running, project: other_project,
          source_pull_request_number: 42, goal: "review")

        result = activity.execute(project_id: project.id, issue_id: issue.id,
          source_pull_request_number: 42, goal: "review")

        expect(result).to include(queued: true)
        expect(result[:agent_run_id]).not_to eq(existing.id)
        expect(project.agent_runs.sole).to have_attributes(source_pull_request_number: 42, goal: "review")
      end

      # @spec TEMPORAL-ORCHESTRATION-012
      it "matches the PR even when the request references a different issue record" do
        existing = create(:agent_run, :running, project: project,
          source_pull_request_number: 42, goal: "review")

        result = activity.execute(project_id: project.id, issue_id: issue.id,
          source_pull_request_number: 42, goal: "review")

        expect(result).to include(agent_run_id: existing.id, queued: false, duplicate: true)
        expect(project.agent_runs.count).to eq(1)
        expect(ProcessRunQueueJob).not_to have_been_enqueued
      end

      it "returns existing run when a queued run exists for the same issue" do
        existing = create(:agent_run, :queued, project: project, issue: issue)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
        expect(AgentRun.where(project: project, issue: issue).count).to eq(1)
        expect(ProcessRunQueueJob).to have_been_enqueued
      end

      # @spec ISSUE-ENHANCEMENT-011
      it "does not consume an enhancement round for a duplicate queue request" do
        existing = create(:agent_run, :queued, project: project, issue: issue, goal: "enhance_issue")

        expect {
          result = activity.execute(project_id: project.id, issue_id: issue.id, goal: "enhance_issue")
          expect(result[:agent_run_id]).to eq(existing.id)
          expect(result[:duplicate]).to be true
        }.not_to change { issue.reload.enhance_issue_rounds }
      end

      it "returns existing run when an active run exists for the same issue" do
        existing = create(:agent_run, :running, project: project, issue: issue)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
        expect(ProcessRunQueueJob).not_to have_been_enqueued
      end

      it "merges draft review round tracking into an existing duplicate run" do
        existing = create(:agent_run, :queued, project: project, issue: issue)

        result = activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          count_toward_draft_review_round: true,
          expected_draft_review_count: 5
        )

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
        expect(existing.reload.count_toward_draft_review_round).to be(true)
        expect(existing.expected_draft_review_count).to eq(5)
      end

      it "merges draft review round tracking into an existing active duplicate run" do
        existing = create(:agent_run, :running, project: project, issue: issue)

        result = activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          count_toward_draft_review_round: true,
          expected_draft_review_count: 5
        )

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
        expect(existing.reload.count_toward_draft_review_round).to be(true)
        expect(existing.expected_draft_review_count).to eq(5)
      end

      # @spec TEMPORAL-ORCHESTRATION-022
      it "re-dispatches the existing queued run for the same PR without duplicating it" do
        existing = create(:agent_run, :queued, project: project,
          source_pull_request_number: 42, custom_prompt: "Fix it")

        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          custom_prompt: "Fix it again"
        )

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
        expect(ProcessRunQueueJob).to have_been_enqueued
      end

      # @spec TEMPORAL-ORCHESTRATION-022
      it "re-dispatches an existing queued run while migrations are pending" do
        existing = create(:agent_run, :queued, project: project, issue: issue)
        allow(ActiveRecord::Migration).to receive(:check_pending_migrations)
          .and_raise(ActiveRecord::PendingMigrationError.new("pending migration"))

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result).to include(agent_run_id: existing.id, duplicate: true)
        expect(AgentRun.where(project: project, issue: issue)).to contain_exactly(existing)
        expect(ProcessRunQueueJob).to have_been_enqueued
      end

      it "treats a rate_limited run as in-flight and does not mint a duplicate for the same issue" do
        existing = create(:agent_run, :rate_limited, project: project, issue: issue)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
        expect(AgentRun.where(project: project, issue: issue).count).to eq(1)
        expect(ProcessRunQueueJob).not_to have_been_enqueued
      end

      it "treats a rate_limited run as in-flight and does not mint a duplicate for the same PR" do
        existing = create(:agent_run, :rate_limited, project: project,
          source_pull_request_number: 42, custom_prompt: "Fix it")

        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          custom_prompt: "Fix it again"
        )

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
        expect(AgentRun.where(project: project, source_pull_request_number: 42).count).to eq(1)
      end

      it "allows queueing when no active/queued run exists for the issue" do
        create(:agent_run, :completed, project: project, issue: issue)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:queued]).to be true
        expect(result[:duplicate]).to be_nil
      end

      it "detects duplicate review-goal runs against the same PR" do
        existing = create(:agent_run, :queued, project: project,
          source_pull_request_number: 42, goal: "review")

        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          goal: "review"
        )

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
      end

      it "skips queueing a review run when a create_pr run is active for the same PR" do
        existing = create(:agent_run, :running, project: project,
          source_pull_request_number: 42, goal: "create_pr")

        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          goal: "review"
        )

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
      end

      it "skips queueing a create_pr run when a review run is active for the same issue" do
        existing = create(:agent_run, :running, project: project, issue: issue,
          source_pull_request_number: 42, goal: "review")

        result = activity.execute(project_id: project.id, issue_id: issue.id, goal: "create_pr")

        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
      end

      it "does not merge draft review tracking onto an existing run with a different goal" do
        existing = create(:agent_run, :running, project: project, issue: issue, goal: "create_pr")

        result = activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          goal: "review",
          count_toward_draft_review_round: true,
          expected_draft_review_count: 5
        )

        expect(result[:duplicate]).to be true
        expect(existing.reload.count_toward_draft_review_round).to be(false)
        expect(existing.expected_draft_review_count).to be_nil
      end
    end

    it "creates a review-goal agent run when goal is review" do
      result = activity.execute(
        project_id: project.id,
        source_pull_request_number: 42,
        goal: "review"
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.goal).to eq("review")
      expect(agent_run.source_pull_request_number).to eq(42)
    end

    # Regression coverage for PR #1077. When a caller targets a PR the goal
    # must be explicit in the call site so initial-sync paths cannot silently
    # queue a default create_pr run for an existing PR. These tests pin the
    # outputs of each explicit goal alongside a source_pull_request_number so
    # that a future refactor relying on the activity-level default is caught.
    describe "#1077 regression: PR-originated runs carry the caller's explicit goal" do
      it "records goal=review on the created run when the caller passes goal: 'review'" do
        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          goal: "review"
        )

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.goal).to eq("review")
        expect(agent_run.source_pull_request_number).to eq(42)
      end

      it "records goal=create_pr on the created run when the caller passes goal: 'create_pr'" do
        result = activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          source_pull_request_number: 42,
          goal: "create_pr"
        )

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.goal).to eq("create_pr")
        expect(agent_run.source_pull_request_number).to eq(42)
      end

      it "deduplicates review-goal PR runs against any in-flight run for the same PR" do
        existing = create(:agent_run, :running, project: project,
          source_pull_request_number: 42, goal: "create_pr")

        result = activity.execute(
          project_id: project.id,
          source_pull_request_number: 42,
          goal: "review"
        )

        # Two runs against the same PR share a branch/worktree, so the second
        # is deduplicated regardless of goal — the poller re-evaluates next cycle.
        expect(result[:agent_run_id]).to eq(existing.id)
        expect(result[:duplicate]).to be true
      end
    end

    # The delegated-work boundary recheck: a bounded authorization that has
    # been revoked or gone stale since admission must not queue new
    # delegated work at any queueing boundary.
    context "with delegated-work boundary rechecks" do
      let(:delegated_project) { create(:project, :with_github_installation, account: user.account, created_by: user) }
      let(:pull_request) do
        create(:issue, :pull_request, project: delegated_project, github_number: 42,
          github_state: "open", pr_review_phase: "ready")
      end

      before do
        FeatureFlags.enable!(:automation_phases, project: delegated_project)
        FeatureFlags.enable!(:project_delegation, project: delegated_project)
        delegated_project.update!(automation_phase_settings: { "phases" => { "coding" => true } })
        create(:project_delegation_posture, project: delegated_project, level: "bounded_delivery")
      end

      def record_current_assessment
        assessment_run = create(:agent_run, :completed, project: delegated_project, issue: pull_request)
        assessment_run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(
          assessment_run, { "criteria" => [], "gaps" => [] }
        ) })
      end

      def authorize_delegated_review
        create(:bounded_delegated_action,
          project: delegated_project,
          issue: pull_request,
          action: "review",
          evidence: Automation::DelegatedActionAdmission.admission_evidence(
            work_item: pull_request, action: "review", acceptance_refs: [ "AC-1" ], stop_before_phase: "merge",
            action_evidence: {
              failure_classification: "review_requested", attempted_recovery: "review",
              current_checks: [ "assessment" ], budget_evidence: "current"
            }
          ))
      end

      it "skips queueing when the governing authorization was revoked" do # @spec PROJECT-DELEGATION-004 BOUNDED-PHASE-AUTHORIZATION-004
        record_current_assessment
        authorization = authorize_delegated_review
        authorization.update!(status: "revoked")

        result = activity.execute(
          project_id: delegated_project.id,
          source_pull_request_number: 42,
          goal: "review"
        )

        expect(result).to include(queued: false, skipped: true, reason: "delegated_boundary_blocked")
        expect(AgentRun.where(project: delegated_project, goal: "review")).to be_empty
        notification = Notification.find_by(source: Automation::DelegatedWorkBoundary::NOTIFICATION_SOURCE)
        expect(notification.metadata).to include("boundary" => "queue")
        expect(notification.metadata["reasons"]).to include("authorization_lifecycle")
      end

      it "queues delegated work whose authorization is still current" do # @spec PROJECT-DELEGATION-004
        record_current_assessment
        authorize_delegated_review

        result = activity.execute(
          project_id: delegated_project.id,
          source_pull_request_number: 42,
          goal: "review"
        )

        expect(result[:queued]).to be(true)
        expect(AgentRun.find(result[:agent_run_id]).status).to eq("queued")
        expect(Notification.count).to eq(0)
      end

      it "passes proposed repair evidence into the bounded admission recheck" do # @spec BOUNDED-PHASE-AUTHORIZATION-006
        evidence = { cycle_evidence: [ "failed_check" ], proposed_repair: "Repair the failed check" }
        blocked_recheck = instance_double(Automation::DelegatedWorkBoundary::Result,
          blocked?: true, boundary: :queue, reasons: [ :scope_correspondence ])
        allow(Automation::DelegatedActionAdmission).to receive(:call).and_return(blocked_recheck)

        result = activity.execute(
          project_id: delegated_project.id,
          source_pull_request_number: 42,
          goal: "layered_verification_repair",
          action_evidence: evidence
        )

        expect(result).to include(queued: false, skipped: true, reason: "delegated_boundary_blocked")
        expect(Automation::DelegatedActionAdmission).to have_received(:call).with(
          hash_including(goal: "layered_verification_repair", action_evidence: evidence.stringify_keys)
        )
      end

      it "persists action evidence for the dequeue recheck" do # @spec BOUNDED-PHASE-AUTHORIZATION-006
        evidence = { cycle_evidence: [ "failed_check" ], proposed_repair: "Repair the failed check" }

        result = activity.execute(
          project_id: delegated_project.id,
          source_pull_request_number: 42,
          goal: "review",
          action_evidence: evidence
        )

        expect(AgentRun.find(result[:agent_run_id]).external_metadata["action_evidence"]).to eq(evidence.stringify_keys)
      end

      it "reports the boundary the caller names, so follow-up retries are attributed" do # @spec PROJECT-DELEGATION-004
        record_current_assessment
        authorization = authorize_delegated_review
        authorization.update!(status: "revoked")

        activity.execute(
          project_id: delegated_project.id,
          source_pull_request_number: 42,
          goal: "review",
          delegated_boundary: "follow_up"
        )

        notification = Notification.find_by(source: Automation::DelegatedWorkBoundary::NOTIFICATION_SOURCE)
        expect(notification.metadata).to include("boundary" => "follow_up")
      end
    end
  end

  def ci_recovery_fixture
    pr_issue = create(:issue, project:, is_pull_request: true, github_number: 42, last_scanned_head_sha: "a" * 40)
    context = Reviews::CurrentHeadCiRecovery.context(
      checks: [ { id: 123, head_sha: "a" * 40, status: "completed", conclusion: "success" } ], head_sha: "a" * 40
    )
    [ pr_issue, context ]
  end
end
