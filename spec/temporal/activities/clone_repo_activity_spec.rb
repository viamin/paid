# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Activities::CloneRepoActivity do
  let(:project) { create(:project, primary_language: "Ruby") }
  let(:agent_run) { create(:agent_run, :running, project: project, container_id: "abc123") }
  let(:activity) { described_class.new }
  let(:container_service) { instance_double(Containers::Provision) }
  let(:git_ops) { instance_double(Containers::GitOperations) }

  describe "#execute" do
    before do
      allow(Containers::Provision).to receive(:reconnect)
        .with(agent_run: agent_run, container_id: "abc123")
        .and_return(container_service)
      allow(Containers::GitOperations).to receive(:new)
        .with(container_service: container_service, agent_run: agent_run)
        .and_return(git_ops)
      allow(git_ops).to receive(:clone_and_setup_branch)
      allow(git_ops).to receive(:install_artifact_excludes)
      allow(git_ops).to receive(:install_git_hooks)
      allow(git_ops).to receive(:install_co_author_hook)
      allow(container_service).to receive(:execute)
      allow(container_service).to receive(:make_workspace_read_only!)

      # Simulate what clone_and_setup_branch does to agent_run
      agent_run.update!(
        branch_name: "paid/paid-agent-#{agent_run.id}-20260215-abc123",
        base_commit_sha: "abc123def456",
        worktree_path: "/workspace"
      )
    end

    it "clones the repo and creates a worktree record" do
      expect(git_ops).to receive(:clone_and_setup_branch)

      result = activity.execute(agent_run_id: agent_run.id)

      expect(result[:agent_run_id]).to eq(agent_run.id)
      expect(result[:branch_name]).to eq(agent_run.branch_name)
      expect(Worktree.find_by(agent_run: agent_run)).to be_present
    end

    it "installs artifact excludes after cloning" do
      expect(git_ops).to receive(:clone_and_setup_branch).ordered
      expect(git_ops).to receive(:install_artifact_excludes).ordered

      activity.execute(agent_run_id: agent_run.id)
    end

    it "stops preparation if an old Paid hook cannot be safely refreshed" do # @spec QUALITY-LOOPS-013
      allow(git_ops).to receive(:install_git_hooks).and_raise(Containers::GitOperations::HookRefreshError, "hook refresh failed")

      expect { activity.execute(agent_run_id: agent_run.id) }
        .to raise_error(Containers::GitOperations::HookRefreshError)
      expect(git_ops).not_to have_received(:install_co_author_hook)
    end

    it "keeps full-suite hooks disabled when the run plans no external database service" do # @spec POLYGLOT-TEST-014 # @spec QUALITY-LOOPS-013
      expect(git_ops).to receive(:install_git_hooks).with(
        lint_command: [ "bundle exec rubocop" ],
        test_command: [],
        mutation_command: "true"
      )

      activity.execute(agent_run_id: agent_run.id)
    end

    context "when a planned database service lacks provisioning evidence" do
      before do
        database_container = create(:service_container, :running, image: "postgres:16", account: project.account)
        create(:project_service_container, project: project, service_container: database_container)
      end

      it "installs lint-only git hooks for Ruby projects" do # @spec QUALITY-LOOPS-004
        expect(git_ops).to receive(:install_git_hooks).with(
          lint_command: [ "bundle exec rubocop" ],
          test_command: [],
          mutation_command: "true"
        )

        activity.execute(agent_run_id: agent_run.id)

        expect(agent_run.reload.external_metadata.fetch("quality_checks_not_executed")).to contain_exactly(
          hash_including(
            "check" => "test",
            "language" => "ruby",
            "status" => "not_executed",
            "reason" => "database_service_provisioning_unavailable"
          )
        )
      end
    end

    it "installs the co-author hook after artifact excludes and git hooks" do
      expect(git_ops).to receive(:install_artifact_excludes).ordered
      expect(git_ops).to receive(:install_git_hooks).ordered
      expect(git_ops).to receive(:install_co_author_hook).ordered

      activity.execute(agent_run_id: agent_run.id)
    end

    it "sets up codegraph after clone and hooks" do
      expect(Containers::TokenOptimization).to receive(:codegraph_setup)
        .with(container_service: container_service)

      activity.execute(agent_run_id: agent_run.id)
    end

    # @spec TEMPORAL-ORCHESTRATION-029
    it "creates the worktree when optional CodeGraph commands fail" do
      allow(container_service).to receive(:execute).and_raise(StandardError, "optional setup failed")

      result = activity.execute(agent_run_id: agent_run.id)

      expect(result[:agent_run_id]).to eq(agent_run.id)
      expect(Worktree.find_by(agent_run: agent_run)).to be_present
    end

    context "when CodeGraph setup is still running" do
      let(:context) { instance_double(Temporalio::Activity::Context, heartbeat: nil) }
      let(:setup_started) { Queue.new }
      let(:setup_release) { Queue.new }

      before do
        allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(context)
        allow(activity).to receive(:with_periodic_heartbeat).and_wrap_original do |method, *args, **kwargs, &block|
          method.call(*args, **kwargs, interval: 0.01, &block)
        end
        allow(Containers::TokenOptimization).to receive(:codegraph_setup) do
          setup_started << true
          raise "setup received no heartbeat" unless setup_release.pop(timeout: 1)
        end
      end

      # @spec TEMPORAL-ORCHESTRATION-029
      it "delivers a heartbeat before the blocking setup completes" do
        allow(context).to receive(:heartbeat) do |stage, *_details|
          setup_release << true if stage == "clone_repo.codegraph_setup" && !setup_started.empty?
        end

        result = activity.execute(agent_run_id: agent_run.id)

        expect(result[:agent_run_id]).to eq(agent_run.id)
        expect(Worktree.find_by(agent_run: agent_run)).to be_present
      end

      # @spec TEMPORAL-ORCHESTRATION-029
      it "propagates cancellation during setup without creating the worktree lease" do
        allow(context).to receive(:heartbeat) do |stage, *_details|
          next unless stage == "clone_repo.codegraph_setup" && !setup_started.empty?

          setup_release << true
          raise Temporalio::Error::CanceledError, "canceled during setup"
        end

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::CanceledError)
        expect(Worktree.find_by(agent_run: agent_run)).to be_nil
      end
    end

    context "when the run is for a layered-verification audit" do
      let(:agent_run) do
        create(:agent_run, :running, project:, issue: nil, goal: "layered_verification_audit", container_id: "abc123")
      end

      # @spec LAYERED-VERIFY-010
      it "seals the checkout after Paid finishes setup" do
        expect(Containers::TokenOptimization).to receive(:codegraph_setup).with(container_service:).ordered
        expect(container_service).to receive(:make_workspace_read_only!).ordered

        activity.execute(agent_run_id: agent_run.id)
      end
    end

    context "when the run is for maintenance" do
      let(:agent_run) do
        create(:agent_run, :running, project: project, issue: nil, goal: "maintenance",
          container_id: "abc123", custom_prompt: "Audit the repository",
          maintenance_guidance: "Audit the repository", maintenance_scope_kind: "broad")
      end

      # @spec MAINT-020
      it "seals the checkout after Paid finishes setup" do
        expect(container_service).to receive(:make_workspace_read_only!)

        activity.execute(agent_run_id: agent_run.id)
      end
    end

    context "when the run provisioned the planned database container" do
      let!(:database_container) { create(:service_container, :running, image: "postgres:16") }

      before do
        create(:project_service_container, project: project, service_container: database_container)
        agent_run.update!(service_container_ids: [ database_container.id ])
        agent_run.record_service_declarations!(
          [ ExecutionRunners::ServiceDeclaration.new(
            name: "postgres", image: database_container.image, port: database_container.port, env: {}, type: :database
          ) ],
          container_ids: [ database_container.id ]
        )
      end

      it "installs git hooks with both lint and test commands" do
        create(:pre_commit_requirement, :mutation_test, account: project.account, project: project, name: "mutant")

        expect(git_ops).to receive(:install_git_hooks).with(
          lint_command: [ "bundle exec rubocop" ],
          test_command: [],
          mutation_command: "RAILS_ENV=test bundle exec mutant run --since HEAD\\~1 --use rspec --jobs 1 --results-dir .mutant/results"
        )

        activity.execute(agent_run_id: agent_run.id)
      end
    end

    context "when project uses a non-DB-dependent language without database container" do
      before do
        project.update!(primary_language: "JavaScript")
      end

      it "keeps the test hook for non-DB-dependent languages" do
        expect(git_ops).to receive(:install_git_hooks).with(
          lint_command: [ "npm run lint" ],
          test_command: [],
          mutation_command: "true"
        )

        activity.execute(agent_run_id: agent_run.id)
      end
    end

    it "raises ActiveRecord::RecordNotFound for invalid agent_run_id" do
      expect { activity.execute(agent_run_id: -1) }.to raise_error(ActiveRecord::RecordNotFound)
    end

    context "when agent_run has an existing PR" do
      let(:github_client) { instance_double(GithubClient) }
      let(:pr_head) { double("pr_head", ref: "existing-feature-branch") } # rubocop:disable RSpec/VerifiedDoubles
      let(:pr_data) { double("pr_data", state: "open", head: pr_head) } # rubocop:disable RSpec/VerifiedDoubles

      before do
        agent_run.update!(source_pull_request_number: 135)

        allow(GithubClient).to receive(:new).and_return(github_client)
        allow(github_client).to receive(:pull_request)
          .with(project.full_name, 135)
          .and_return(pr_data)
        allow(git_ops).to receive(:clone_and_checkout_branch)

        agent_run.update!(
          branch_name: "existing-feature-branch",
          base_commit_sha: "abc123def456",
          worktree_path: "/workspace"
        )
      end

      it "checks out the existing PR branch instead of creating a new one" do
        expect(git_ops).to receive(:clone_and_checkout_branch).with(
          branch_name: "existing-feature-branch",
          pull_request_number: 135
        )
        expect(git_ops).not_to receive(:clone_and_setup_branch)

        activity.execute(agent_run_id: agent_run.id)
      end

      context "when an automatic prepared checkout fails verification" do
        let(:ordinary_service) { instance_double(Containers::Provision) }
        let(:ordinary_git_ops) { instance_double(Containers::GitOperations) }

        before do
          dependency_build = create(:review_dependency_build, project: project, status: "succeeded", receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
          image = create(:agent_image, account: project.account, architecture: "arm64", provenance: { "review_dependencies" => dependency_build.manifest })
          dependency_build.update!(agent_image: image)
          FeatureFlags.enable!(:automatic_prepared_review_dependencies, project: project)
          FeatureFlags.disable!(:execution_runner_enabled, project: project)
          selection = ReviewDependencyImages::Selection.for_automatic_review(project: project, image_id: image.id)
          agent_run.update!(goal: "review", started_at: nil, expected_remote_head_sha: "c" * 40, container_host: "local",
            authority_grants: { "grants" => [ { "kind" => "test" } ] }, external_metadata: {
              ReviewDependencyImages::Selection::KEY => selection,
              ReviewDependencyImages::AutomaticSelection::KEY => { "version" => 1, "status" => "selected", "agent_image_id" => image.id }
            })
          allow(container_service).to receive(:container).and_return(instance_double(Docker::Container,
            info: { "Image" => dependency_build.receipt["local_image_id"], "Config" => { "User" => "agent" } }))
          allow(container_service).to receive(:execute).with(array_including("ruby", "-e"), timeout: 30, stream: false)
            .and_return(Containers::Provision::Result.success(exit_code: 1))
          allow(container_service).to receive(:cleanup).with(force: true).and_return(true)
          allow(Containers::Provision).to receive(:reconnect).with(agent_run: agent_run, container_id: "abc123", worktree_path: "/workspace").and_return(container_service)
          allow(Containers::Provision).to receive(:reconnect).with(agent_run: agent_run, container_id: "ordinary").and_return(ordinary_service)
          allow(Containers::Provision).to receive(:new).and_return(ordinary_service)
          allow(ordinary_service).to receive(:provision).and_return(Containers::Provision::Result.success(container_id: "ordinary", container_host: "local"))
          allow(Containers::PoolManager).to receive(:new).and_return(instance_double(Containers::PoolManager, acquire: nil))
          allow(Containers::GitOperations).to receive(:new).with(container_service: ordinary_service, agent_run: agent_run).and_return(ordinary_git_ops)
          allow(ordinary_git_ops).to receive_messages(clone_and_restore_branch: nil, checkout_commit: "c" * 40,
            install_artifact_excludes: nil, install_git_hooks: nil, install_co_author_hook: nil)
          allow(ordinary_service).to receive(:execute)
        end

        it "continues in one ordinary container at the checked-out head and reuses it on activity retry" do # @spec CONTAINER-RUNTIME-081
          expect { activity.execute(agent_run_id: agent_run.id) }.not_to change(AgentRun, :count)
          expect(agent_run.reload.container_id).to eq("ordinary")
          expect(ordinary_git_ops).to have_received(:clone_and_restore_branch).with(branch_name: "existing-feature-branch", base_commit_sha: "abc123def456", pull_request_number: 135)
          expect(ordinary_git_ops).to have_received(:checkout_commit).with("c" * 40)
          expect(git_ops).not_to have_received(:install_artifact_excludes)
          expect(ordinary_git_ops).to have_received(:install_artifact_excludes)
          expect(agent_run.external_metadata.dig("review_dependency_capability", "status")).to eq("unavailable")

          expect { activity.execute(agent_run_id: agent_run.id) }.not_to change(Worktree, :count)
          expect(ordinary_service).to have_received(:provision).once
          expect(container_service).to have_received(:cleanup).once
        end

        it "keeps an explicit prepared-image failure strict" do # @spec CONTAINER-RUNTIME-068
          metadata = agent_run.external_metadata
          metadata[ReviewDependencyImages::Selection::KEY].delete("selection_mode")
          agent_run.update!(external_metadata: metadata)
          FeatureFlags.enable!(:prepared_review_dependencies, project: project)

          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::ApplicationError) { |error| expect(error.type).to eq("PreparedReviewEnvironmentUnavailable") }
          expect(ordinary_service).not_to have_received(:provision)
          expect(container_service).not_to have_received(:cleanup)
        end
      end

      context "when fixing a merge conflict for an upstream PR" do
        let(:project) { create(:project, :upstream_pr_target) }
        let(:fork_head) { OpenStruct.new(ref: "existing-feature-branch", repo: OpenStruct.new(full_name: project.full_name)) }
        let(:pr_data) { OpenStruct.new(state: "open", head: fork_head) }

        before do
          agent_run.update!(focus: "merge_conflict")
          allow(github_client).to receive(:pull_request)
            .with(project.upstream_full_name, 135)
            .and_return(pr_data)
        end

        it "checks out only the fork-owned head branch" do # @spec UPSTREAM-GATE-006
          expect(git_ops).to receive(:clone_and_checkout_branch).with(
            branch_name: "existing-feature-branch",
            pull_request_number: 135
          )

          activity.execute(agent_run_id: agent_run.id)

          expect(github_client).to have_received(:pull_request).with(project.upstream_full_name, 135)
        end

        it "rejects a conflict fix whose head is owned by the upstream repository" do # @spec UPSTREAM-GATE-006
          upstream_head = OpenStruct.new(ref: "main", repo: OpenStruct.new(full_name: project.upstream_full_name))
          allow(github_client).to receive(:pull_request)
            .with(project.upstream_full_name, 135)
            .and_return(OpenStruct.new(state: "open", head: upstream_head))

          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::ApplicationError, /fork-owned PR head branch/) do |error|
              expect(error.type).to eq("UpstreamConflictFixTargetRejected")
            end
          expect(git_ops).not_to have_received(:clone_and_checkout_branch)
        end
      end

      it "installs artifact excludes after checking out existing PR branch" do
        expect(git_ops).to receive(:clone_and_checkout_branch).ordered
        expect(git_ops).to receive(:install_artifact_excludes).ordered

        activity.execute(agent_run_id: agent_run.id)
      end

      it "keeps full-suite hooks disabled when the run plans no external database service" do # @spec POLYGLOT-TEST-014
        expect(git_ops).to receive(:install_git_hooks).with(
          lint_command: [ "bundle exec rubocop" ],
          test_command: [],
          mutation_command: "true"
        )

        activity.execute(agent_run_id: agent_run.id)
      end

      it "installs the co-author hook after artifact excludes and git hooks" do
        expect(git_ops).to receive(:install_artifact_excludes).ordered
        expect(git_ops).to receive(:install_git_hooks).ordered
        expect(git_ops).to receive(:install_co_author_hook).ordered

        activity.execute(agent_run_id: agent_run.id)
      end

      context "when the run provisioned the planned database container" do
        let!(:database_container) { create(:service_container, :running, image: "postgres:16") }

        before do
          create(:project_service_container, project: project, service_container: database_container)
          agent_run.update!(service_container_ids: [ database_container.id ])
          agent_run.record_service_declarations!(
            [ ExecutionRunners::ServiceDeclaration.new(
              name: "postgres", image: database_container.image, port: database_container.port, env: {}, type: :database
            ) ],
            container_ids: [ database_container.id ]
          )
        end

        it "installs git hooks with both lint and test commands" do
          create(:pre_commit_requirement, :mutation_test, account: project.account, project: project, name: "mutant")

          expect(git_ops).to receive(:install_git_hooks).with(
            lint_command: [ "bundle exec rubocop" ],
            test_command: [],
            mutation_command: "RAILS_ENV=test bundle exec mutant run --since HEAD\\~1 --use rspec --jobs 1 --results-dir .mutant/results"
          )

          activity.execute(agent_run_id: agent_run.id)
        end
      end

      context "when PR is closed" do
        let(:pr_data) { double("pr_data", state: "closed", head: pr_head) } # rubocop:disable RSpec/VerifiedDoubles

        it "raises StalePullRequest error" do
          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::ApplicationError, /PR #135 is closed/) do |error|
              expect(error.type).to eq("StalePullRequest")
            end
        end

        it "does not attempt clone or checkout" do
          expect(git_ops).not_to receive(:clone_and_checkout_branch)
          expect(git_ops).not_to receive(:clone_and_setup_branch)

          begin
            activity.execute(agent_run_id: agent_run.id)
          rescue Temporalio::Error::ApplicationError
            # expected
          end
        end
      end

      context "when PR is merged (GitHub API returns state=closed for merged PRs)" do
        let(:pr_data) { double("pr_data", state: "closed", head: pr_head) } # rubocop:disable RSpec/VerifiedDoubles

        it "raises StalePullRequest error" do
          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::ApplicationError, /PR #135 is closed/) do |error|
              expect(error.type).to eq("StalePullRequest")
            end
        end
      end

      it "reclaims a cleaned worktree record with the same branch name" do
        old_agent_run = create(:agent_run, project: project)
        create(:worktree, :cleaned, project: project, agent_run: old_agent_run,
          branch_name: "existing-feature-branch", created_at: 3.days.ago)

        freeze_time do
          activity.execute(agent_run_id: agent_run.id)

          worktree = Worktree.find_by(project: project, branch_name: "existing-feature-branch")
          expect(worktree.agent_run).to eq(agent_run)
          expect(worktree).to be_active
          expect(worktree.pushed).to be(false)
          expect(worktree.created_at).to eq(Time.current)
          expect(Worktree.stale).not_to include(worktree)
        end
      end

      it "reclaims a cleanup_failed worktree record with the same branch name" do
        old_agent_run = create(:agent_run, project: project)
        create(:worktree, :cleanup_failed, project: project, agent_run: old_agent_run,
          branch_name: "existing-feature-branch", created_at: 3.days.ago)

        freeze_time do
          activity.execute(agent_run_id: agent_run.id)

          worktree = Worktree.find_by(project: project, branch_name: "existing-feature-branch")
          expect(worktree.agent_run).to eq(agent_run)
          expect(worktree).to be_active
          expect(worktree.pushed).to be(false)
          expect(worktree.created_at).to eq(Time.current)
          expect(Worktree.stale).not_to include(worktree)
        end
      end

      it "is idempotent when retried with an active worktree from the same agent_run" do
        create(:worktree, :active, project: project, agent_run: agent_run, branch_name: "existing-feature-branch")

        expect { activity.execute(agent_run_id: agent_run.id) }.not_to change(Worktree, :count)

        worktree = Worktree.find_by(project: project, branch_name: "existing-feature-branch")
        expect(worktree.agent_run).to eq(agent_run)
        expect(worktree).to be_active
      end

      it "reclaims an active worktree when the owning agent_run has finished" do
        failed_agent_run = create(:agent_run, :failed, project: project)
        create(:worktree, :active, project: project, agent_run: failed_agent_run,
          branch_name: "existing-feature-branch", created_at: 3.days.ago)

        freeze_time do
          activity.execute(agent_run_id: agent_run.id)

          worktree = Worktree.find_by(project: project, branch_name: "existing-feature-branch")
          expect(worktree.agent_run).to eq(agent_run)
          expect(worktree).to be_active
          expect(worktree.pushed).to be(false)
          expect(worktree.created_at).to eq(Time.current)
        end
      end

      # @spec PR-BRANCH-PUBLISH-013 PR-BRANCH-PUBLISH-014
      it "hands a verified parked producer's branch lease to a review without changing producer recovery" do
        delivery_sha = "d" * 40
        producer = create(:agent_run, project:, status: "waiting_recovery", goal: "create_pr",
          branch_name: "existing-feature-branch", result_commit_sha: delivery_sha,
          temporal_workflow_id: "completed-source-closeout-workflow",
          reconciliation: { "source_closure_recovery" => { "commit_sha" => delivery_sha } })
        create(:worktree, :active, project:, agent_run: producer, branch_name: "existing-feature-branch", pushed: true)
        agent_run.update!(goal: "review", source_pull_request_number: 135, expected_remote_head_sha: delivery_sha)

        activity.execute(agent_run_id: agent_run.id)

        expect(Worktree.find_by(project:, branch_name: "existing-feature-branch").agent_run).to eq(agent_run)
        expect(producer.reload).to have_attributes(status: "waiting_recovery", result_commit_sha: delivery_sha)
        expect(producer.reconciliation.dig("source_closure_recovery", "commit_sha")).to eq(delivery_sha)
      end

      # @spec PR-BRANCH-PUBLISH-013
      it "does not reclaim a parked producer with a live execution resource" do
        producer = create(:agent_run, project:, status: "waiting_recovery", goal: "create_pr",
          branch_name: "existing-feature-branch", result_commit_sha: "d" * 40,
          container_id: "still-running-producer")
        create(:worktree, :active, project:, agent_run: producer, branch_name: "existing-feature-branch")
        agent_run.update!(goal: "review", source_pull_request_number: 135, expected_remote_head_sha: "d" * 40)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /active worktree from agent run/)
      end

      # @spec PR-BRANCH-PUBLISH-013
      it "does not reclaim a parked producer with a live recovery claim" do
        producer = create(:agent_run, project:, status: "waiting_recovery", goal: "create_pr",
          branch_name: "existing-feature-branch", result_commit_sha: "d" * 40,
          reconciliation: { "source_closure_recovery" => { "claimed_at" => Time.current.iso8601 } })
        create(:worktree, :active, project:, agent_run: producer, branch_name: "existing-feature-branch")
        agent_run.update!(goal: "review", source_pull_request_number: 135, expected_remote_head_sha: "d" * 40)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /active worktree from agent run/)
      end

      # @spec PR-BRANCH-PUBLISH-014
      it "does not reclaim an unverified or changed producer delivery" do
        producer = create(:agent_run, project:, status: "waiting_recovery", goal: "create_pr",
          branch_name: "existing-feature-branch", result_commit_sha: "d" * 40)
        create(:worktree, :active, project:, agent_run: producer, branch_name: "existing-feature-branch")
        agent_run.update!(goal: "review", source_pull_request_number: 135, expected_remote_head_sha: "e" * 40)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /active worktree from agent run/)
      end

      it "raises WorktreeConflict when an active worktree belongs to a different running agent_run" do
        other_agent_run = create(:agent_run, :running, project: project)
        create(:worktree, :active, project: project, agent_run: other_agent_run, branch_name: "existing-feature-branch")

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /active worktree from agent run/)
      end

      it "retries and reclaims when find_by misses a cleaned worktree and create! raises RecordInvalid" do
        old_agent_run = create(:agent_run, project: project)
        cleaned_worktree = create(:worktree, :cleaned, project: project, agent_run: old_agent_run,
          branch_name: "existing-feature-branch", created_at: 3.days.ago)

        # Simulate find_by returning nil on the first call (as observed in
        # production), then finding the record on the retry after RecordInvalid.
        call_count = 0
        allow(Worktree).to receive(:find_by).and_wrap_original do |method, **args|
          call_count += 1
          call_count == 1 ? nil : method.call(**args)
        end

        activity.execute(agent_run_id: agent_run.id)

        cleaned_worktree.reload
        expect(cleaned_worktree.agent_run).to eq(agent_run)
        expect(cleaned_worktree).to be_active
      end
    end
  end
end
