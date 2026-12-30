# frozen_string_literal: true

require "rails_helper"

RSpec.describe MainCi::MergeGate do
  let(:project) { create(:project, review_settings: { "main_ci_recovery" => {
    "enabled" => true, "required_workflows" => [ ".github/workflows/ci.yml" ], "executor_revision" => "e" * 40
  } }) }
  let(:client) { instance_double(GithubClient) }
  let(:head) { "b" * 40 }
  let(:impact_policy) { { "mode" => "selective", "required_workflows" => {
      ".github/workflows/ci.yml" => [ "test" ], ".github/workflows/system_tests.yml" => [ "system" ]
    } } }

  before do
    allow(client).to receive_messages(pull_request_ci_context: { head: head, base: head, base_ref: "main", default_branch: "main", default_sha: head }, full_verification_runs: [], workflow_attempt_jobs: [], file_content: '{"mode":"shadow"}')
  end

  # @spec MAIN-CI-009
  it "denies selected evidence while recovery is disabled" do
    project.update!(review_settings: {})
    allow(client).to receive_messages(file_content: impact_policy.to_json, full_verification_runs: [ {
      id: 5, run_attempt: 2, path: ".github/workflows/ci.yml", event: "pull_request",
      head_sha: head, status: "completed", conclusion: "success"
    } ], workflow_attempt_jobs: [ {
      id: 8, run_id: 5, head_sha: head, name: "test", status: "completed", conclusion: "success",
      steps: [ { name: "Verified test scope selected base #{head} integration #{'c' * 40}", status: "completed", conclusion: "success" } ]
    } ])

    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
  end

  # @spec MAIN-CI-007 MAIN-CI-009
  it "allows an ordinary adapter merge when disabled recovery cannot read GitHub execution evidence" do
    project.update!(review_settings: {})
    calls = 0
    allow(client).to receive(:pull_request_ci_context) do
      calls += 1
      raise GithubClient::Error, "unavailable" if calls > 1

      { head: head, base: head, base_ref: "main", default_branch: "main", default_sha: head }
    end
    allow(client).to receive(:merge_pull_request).with(project.full_name, 42, merge_method: "squash",
      commit_title: nil, commit_message: nil, expected_head_sha: head).and_return(merged: true, sha: "d" * 40)

    adapter = Automation::Providers::Github::RepositoryProvider.new(project, client: client)
    expect(adapter.merge_pull_request(repo: project.full_name, number: 42, method: :squash).merged).to be(true)
  end

  context "with selected verification" do
    let(:base) { "a" * 40 }
    let(:refs) { { head: head, base: base, base_ref: "main", default_branch: "main", default_sha: base } }
    let(:marker) { { name: "Verified test scope selected base #{base} integration #{'c' * 40}", status: "completed", conclusion: "success" } }

    before do
      project.update!(review_settings: project.review_settings.deep_merge("main_ci_recovery" => { "required_workflows" => impact_policy.fetch("required_workflows").keys }))
      MainCiState.create!(project: project, account: project.account, status: "healthy", verified_sha: base)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("PAID_EXECUTOR_REVISION").and_return("e" * 40)
      allow(client).to receive(:full_verification_runs) do |_repo, **options|
        paths = options.fetch(:event, "push") == "pull_request" ? [ ".github/workflows/ci.yml" ] : impact_policy.fetch("required_workflows").keys
        paths.each_with_index.map do |path, index|
          { id: 5 + index, run_attempt: 2, path: path, event: options.fetch(:event, "push"),
            head_branch: "main", head_sha: options.fetch(:sha), status: "completed", conclusion: "success" }
        end
      end
      allow(client).to receive_messages(file_content: impact_policy.to_json, pull_request_ci_context: refs, default_branch_head: { branch: "main", sha: base }, workflow_attempt_jobs: [ {
        id: 8, run_id: 5, head_sha: head, name: "test", status: "completed", conclusion: "success", steps: [ marker ]
      } ])
    end

    context "with explicitly authorized manual recovery" do
      let(:manual_policy) { JSON.parse(Rails.root.join(".github/test-impact-policy.json").read) }
      let(:system_job) do
        { id: 10, run_id: 11, head_sha: base, name: "system", status: "completed", conclusion: "success", steps: [] }
      end
      let(:main_marker) { { name: "Verified test scope full base  integration #{base}", status: "completed", conclusion: "success" } }

      before do
        project.update!(review_settings: {})
        allow(client).to receive(:file_content).and_return(manual_policy.to_json)
        allow(client).to receive(:full_verification_runs).with(project.full_name, sha: base, branch: "main", event: "push").and_return(
          impact_policy.fetch("required_workflows").keys.map.with_index do |path, index|
            { id: 10 + index, run_attempt: 2, path: path, event: "push", head_branch: "main", head_sha: base,
              status: "completed", conclusion: "success" }
          end
        )
        allow(client).to receive(:workflow_attempt_jobs).with(project.full_name, run_id: 10, attempt: 2).and_return([ {
          id: 9, run_id: 10, head_sha: base, name: "test", status: "completed", conclusion: "success", steps: [ main_marker ]
        } ])
        allow(client).to receive(:workflow_attempt_jobs).with(project.full_name, run_id: 11, attempt: 2).and_return([ system_job ])
      end

      def allowed?
        described_class.allowed?(project: project, number: 42, head_sha: head, client: client)
      end

      # @spec MAIN-CI-012
      it "allows a selected PR on fully verified main without an executor or stored recovery state" do
        MainCiState.find_by!(project: project).destroy!
        allow(ENV).to receive(:[]).with("PAID_EXECUTOR_REVISION").and_return(nil)
        expect(allowed?).to be(true)
      end

      # @spec MAIN-CI-012
      it "requires explicit manual merge authorization" do
        manual_policy.fetch("selective_acceptance").delete("manual_auto_merge")
        allow(client).to receive(:file_content).and_return(manual_policy.to_json)
        expect(allowed?).to be(false)
      end

      # @spec MAIN-CI-012
      it "rejects a policy the selector would reject even with explicit merge authorization" do
        manual_policy.fetch("selective_acceptance").delete("evidence")
        allow(client).to receive(:file_content).and_return(manual_policy.to_json)
        expect(allowed?).to be(false)
      end

      # @spec MAIN-CI-012
      it "requires exactly one successful named job from the correct run even when the workflow is green" do
        [ [], [ system_job, system_job ], [ system_job.merge(conclusion: "skipped") ],
          [ system_job.merge(head_sha: head) ], [ system_job.merge(run_id: 12) ] ].each do |jobs|
          allow(client).to receive(:workflow_attempt_jobs).with(project.full_name, run_id: 11, attempt: 2).and_return(jobs)
          expect(allowed?).to be(false)
        end
      end

      # @spec MAIN-CI-012
      it "rejects missing, pending or failing current main workflows" do
        push = { sha: base, branch: "main", event: "push" }
        runs = client.full_verification_runs(project.full_name, **push)
        allow(client).to receive(:full_verification_runs).with(project.full_name, **push).and_return(runs.take(1))
        expect(allowed?).to be(false)
        %w[in_progress failure].each do |result|
          latest = runs.last.merge(id: 12, status: result == "failure" ? "completed" : result, conclusion: result)
          allow(client).to receive(:full_verification_runs).with(project.full_name, **push).and_return(runs + [ latest ])
          expect(allowed?).to be(false)
        end
      end

      # @spec MAIN-CI-012
      it "explains a blocked manual merge without attempting the write" do
        system_job[:conclusion] = "skipped"
        adapter = Automation::Providers::Github::RepositoryProvider.new(project, client: client)
        expect(client).not_to receive(:merge_pull_request)
        expect { adapter.merge_pull_request(repo: project.full_name, number: 42, method: :squash) }
          .to raise_error(Automation::Providers::RepositoryProvider::TechnicalMergeBlocked, /full push verification on the current default branch/)
      end

      # @spec MAIN-CI-012
      it "requires full test scope for the exact current main revision" do
        main_marker[:name] = "Verified test scope full base  integration #{'d' * 40}"
        expect(allowed?).to be(false)
        main_marker[:name] = "Verified test scope selected base #{base} integration #{base}"
        expect(allowed?).to be(false)
      end

      # @spec MAIN-CI-012
      it "does not bypass an enabled recovery policy when the executor is unavailable" do
        project.update!(review_settings: { "main_ci_recovery" => {
          "enabled" => true, "executor_revision" => "f" * 40, "required_workflows" => impact_policy.fetch("required_workflows").keys
        } })
        expect(allowed?).to be(false)
      end

      # @spec MAIN-CI-012
      it "rejects a default branch advance during verification" do
        allow(client).to receive(:pull_request_ci_context).and_return(refs, refs.merge(default_sha: "d" * 40))
        expect(allowed?).to be(false)
      end

      # @spec MAIN-CI-012
      it "rejects a tested base with no verified ancestry" do
        marker[:name] = "Verified test scope selected base #{'d' * 40} integration #{'c' * 40}"
        allow(client).to receive(:compare).and_return(double(status: "diverged"))
        expect(allowed?).to be(false)
      end

      context "when main advanced after selected CI" do
        def tested_base
          "d" * 40
        end

        before do
          marker[:name] = "Verified test scope selected base #{tested_base} integration #{'c' * 40}"
          allow(client).to receive(:compare).with(project.full_name, tested_base, base)
            .and_return(double(status: "ahead", merge_base_commit: double(sha: tested_base)))
          runs = client.full_verification_runs(project.full_name, sha: base, branch: "main", event: "push")
          allow(client).to receive(:full_verification_runs).with(project.full_name, sha: tested_base, branch: "main", event: "push")
            .and_return(runs.map { |run| run.merge(id: run[:id] + 10, head_sha: tested_base) })
          allow(client).to receive(:workflow_attempt_jobs).with(project.full_name, run_id: 20, attempt: 2).and_return([ {
            id: 19, run_id: 20, head_sha: tested_base, name: "test", status: "completed", conclusion: "success",
            steps: [ main_marker.merge(name: "Verified test scope full base  integration #{tested_base}") ]
          } ])
          allow(client).to receive(:workflow_attempt_jobs).with(project.full_name, run_id: 21, attempt: 2)
            .and_return([ system_job.merge(id: 20, run_id: 21, head_sha: tested_base) ])
        end

        # @spec MAIN-CI-012
        it "accepts the same PR head tested against a fully verified ancestor" do
          expect(allowed?).to be(true)
          expect(client).to have_received(:file_content).with(project.full_name, path: ".github/test-impact-policy.json", ref: base).once
          expect(client).not_to have_received(:default_branch_head)
        end

        # @spec MAIN-CI-012
        it "denies an ancestor with a skipped required job" do
          allow(client).to receive(:workflow_attempt_jobs).with(project.full_name, run_id: 21, attempt: 2).and_return([])
          expect(allowed?).to be(false)
        end

        # @spec MAIN-CI-012
        it "denies a changed selection policy" do
          allow(client).to receive(:file_content).with(project.full_name, path: ".github/test-impact-policy.json", ref: tested_base)
            .and_return(impact_policy.to_json)
          expect(allowed?).to be(false)
        end

        # @spec MAIN-CI-012
        it "denies a base without complete push evidence" do
          allow(client).to receive(:full_verification_runs).with(project.full_name, sha: tested_base, branch: "main", event: "push")
            .and_return([])
          expect(allowed?).to be(false)
        end
      end
    end

    # @spec MAIN-CI-009
    it "allows selected verification with available recovery and healthy current main" do
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(true)
    end

    # @spec MAIN-CI-009
    it "binds an omitted provider merge head to fresh verified refs" do
      allow(client).to receive(:merge_pull_request).with(project.full_name, 42, merge_method: "squash",
        commit_title: nil, commit_message: nil, expected_head_sha: head).and_return({ merged: true, sha: "d" * 40 })
      adapter = Automation::Providers::Github::RepositoryProvider.new(project, client: client)
      result = adapter.merge_pull_request(repo: project.full_name, number: 42, method: :squash)
      expect(result.merged).to be(true)
    end

    # @spec MAIN-CI-009
    it "reports an already merged selected PR without attempting another merge" do
      MainCiState.find_by!(project: project).update!(status: "failing", episode_key: SecureRandom.uuid)
      allow(client).to receive(:pull_request_ci_context).and_return(refs.merge(merged: true, merge_sha: "d" * 40))
      expect(client).not_to receive(:merge_pull_request)
      adapter = Automation::Providers::Github::RepositoryProvider.new(project, client: client)
      result = adapter.merge_pull_request(repo: project.full_name, number: 42, method: :squash, expected_head_sha: head)
      expect(result.merged).to be(true)
      expect(result.sha).to eq("d" * 40)
    end

    # @spec MAIN-CI-009
    it "requires recovery to cover the policy's complete full-verification workflows" do
      project.update!(review_settings: project.review_settings.deep_merge("main_ci_recovery" => { "required_workflows" => [ ".github/workflows/ci.yml" ] }))
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end

    # @spec MAIN-CI-008 MAIN-CI-009
    it "does not report success against a repointed project held by the caller" do
      Project.find(project.id).update!(repo: "different-repository")
      allow(Ci::StagePolicy).to receive(:for_merge).and_return(Ci::StagePolicy.new({}))
      allow(client).to receive(:pull_request_ci_context).and_return(refs.merge(merged: true, merge_sha: "d" * 40))
      adapter = Automation::Providers::Github::RepositoryProvider.new(project, client: client)
      expect {
        adapter.merge_pull_request(repo: project.full_name, number: 42, method: :squash, expected_head_sha: head)
      }.to raise_error(Automation::Providers::RepositoryProvider::ProviderError, /identity/)
    end

    # @spec MAIN-CI-009
    it "denies selected verification when the configured executor is unavailable" do
      allow(ENV).to receive(:[]).with("PAID_EXECUTOR_REVISION").and_return("d" * 40)
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end

    # @spec MAIN-CI-009
    it "does not waive current-main full verification" do
      allow(client).to receive(:full_verification_runs).with(project.full_name, sha: base, branch: "main", event: "push").and_return([])
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end

    # @spec MAIN-CI-009
    it "rejects a changed integration base after selected CI completed" do
      refs[:base] = "d" * 40
      refs[:default_sha] = "d" * 40
      allow(client).to receive(:default_branch_head).and_return(branch: "main", sha: "d" * 40)
      MainCiState.find_by!(project: project).update!(verified_sha: "d" * 40)
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end

    # @spec MAIN-CI-009
    it "accepts historical PR base metadata while current default main matches the tested integration" do
      refs[:base] = "f" * 40
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(true)
    end

    # @spec MAIN-CI-009
    it "rejects a cached default-branch snapshot for a full fallback" do
      marker[:name] = "Verified test scope full base #{base} integration #{'c' * 40}"
      refs[:default_sha] = "d" * 40
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end

    # @spec MAIN-CI-009
    it "rejects retargeting even when both branches have the same SHA" do
      refs[:base_ref] = "release"
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end

    # @spec MAIN-CI-009
    it "retains normal full-fallback authorization without requiring the executor online" do
      marker[:name] = "Verified test scope full base #{base} integration #{'c' * 40}"
      allow(ENV).to receive(:[]).with("PAID_EXECUTOR_REVISION").and_return("d" * 40)
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(true)
    end

    # @spec MAIN-CI-009
    it "never admits selected results to the repair lane" do
      MainCiState.find_by!(project: project).update!(status: "failing", episode_key: SecureRandom.uuid)
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end
  end

  # @spec MAIN-CI-008 OPERATOR-INBOX-002K
  it "refreshes batched Inbox policy after a separately persisted opt-in" do
    configured_policy = project.review_settings.deep_dup
    project.update!(review_settings: {})
    issue = create(:issue, :pull_request, project: project)
    expect(described_class.blocked_issue_ids([ issue ])).to be_empty
    Project.find(project.id).update!(review_settings: configured_policy)

    expect(described_class.blocked_issue_ids([ issue ])).to eq([ issue.id ])
  end

  # @spec MAIN-CI-008 OPERATOR-INBOX-002K
  it "rejects a batched Inbox project repointed to another repository" do
    project.update!(review_settings: {})
    issue = create(:issue, :pull_request, project: project)
    Project.find(project.id).update!(repo: "other-repository")

    expect(described_class.blocked_issue_ids([ issue ])).to eq([ issue.id ])
  end

  # @spec MAIN-CI-008 OPERATOR-INBOX-002K
  it "does not reuse cached disabled policy in batched Inbox reads" do
    configured_policy = project.review_settings.deep_dup
    project.update!(review_settings: {})
    issue = create(:issue, :pull_request, project: project)

    Project.cache do
      expect(described_class.blocked_issue_ids([ issue ])).to be_empty
      Project.connection_pool.with_connection do |connection|
        connection.raw_connection.exec_params("UPDATE projects SET review_settings = $1::jsonb WHERE id = $2",
          [ configured_policy.to_json, project.id ])
      end
      expect(described_class.blocked_issue_ids([ issue ])).to eq([ issue.id ])
    end
  end

  # @spec MAIN-CI-008 OPERATOR-INBOX-002K
  it "keeps healthy-to-failing transitions visible in batched Inbox reads" do
    state = MainCiState.create!(project: project, account: project.account, status: "healthy", verified_sha: head)
    issue = create(:issue, :pull_request, project: project)

    MainCiState.cache do
      expect(described_class.blocked_issue_ids([ issue ])).to be_empty
      MainCiState.connection_pool.with_connection do |connection|
        connection.raw_connection.exec_params("UPDATE main_ci_states SET status = 'failing', episode_key = $1 WHERE id = $2",
          [ SecureRandom.uuid, state.id ])
      end
      expect(described_class.blocked_issue_ids([ issue ])).to eq([ issue.id ])
    end
  end

  # @spec MAIN-CI-008
  it "enforces policy enabled after the merge caller loaded its project" do
    configured_policy = project.review_settings.deep_dup
    project.update!(review_settings: {})
    Project.find(project.id).update!(review_settings: configured_policy)

    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    expect(project.review_settings).to eq({})
  end

  # @spec MAIN-CI-008
  it "uses the persisted required workflows when checking healthy main" do
    configured_policy = project.review_settings.deep_dup
    project.update!(review_settings: {})
    Project.find(project.id).update!(review_settings: configured_policy)
    MainCiState.create!(project: project, account: project.account, status: "healthy", verified_sha: head)
    allow(client).to receive_messages(default_branch_head: { branch: "main", sha: head }, full_verification_runs: [])

    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
  end

  # @spec MAIN-CI-008
  it "does not reuse cached disabled policy after an external settings change" do
    configured_policy = project.review_settings.deep_dup
    project.update!(review_settings: {})

    Project.cache do
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(true)
      Project.connection_pool.with_connection do |connection|
        connection.raw_connection.exec_params("UPDATE projects SET review_settings = $1::jsonb WHERE id = $2",
          [ configured_policy.to_json, project.id ])
      end
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end
  end

  # @spec MAIN-CI-008
  it "does not reuse cached healthy state after an external failure transition" do
    state = MainCiState.create!(project: project, account: project.account, status: "healthy", verified_sha: head)
    result = { id: 1, run_attempt: 1, path: ".github/workflows/ci.yml", event: "push", head_branch: "main",
      head_sha: head, status: "completed", conclusion: "success" }
    allow(client).to receive_messages(default_branch_head: { branch: "main", sha: head }, full_verification_runs: [ result ])

    MainCiState.cache do
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(true)
      MainCiState.connection_pool.with_connection do |connection|
        connection.raw_connection.exec_params("UPDATE main_ci_states SET status = 'failing', episode_key = $1 WHERE id = $2",
          [ SecureRandom.uuid, state.id ])
      end
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end
  end

  # @spec MAIN-CI-008
  it "rejects a deleted project held by the merge caller" do
    project.update!(review_settings: {})
    Project.find(project.id).destroy!

    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
  end

  # @spec MAIN-CI-008
  it "rejects a project repointed to a different repository" do
    project.update!(review_settings: {})
    Project.find(project.id).update!(repo: "repointed-repository")

    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
  end

  # @spec MAIN-CI-008
  it "rejects the caller's previous account identity" do
    project.update!(review_settings: {})
    other = create(:account)
    token = create(:github_token, account: other)
    # Exercise an externally reassigned row independently of model callbacks.
    Project.where(id: project.id).update_all( # rubocop:disable Rails/SkipsModelValidations
      account_id: other.id, github_token_id: token.id, github_installation_id: nil)

    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
  end

  # @spec MAIN-CI-005 MAIN-CI-008
  it "rejects cached repair-run provenance after a separately persisted head change" do
    run = create(:agent_run, :completed, project: project, pull_request_number: 42, result_commit_sha: head)
    state = MainCiState.create!(project: project, account: project.account, status: "repair_queued",
      repair_run: run, episode_key: SecureRandom.uuid)
    run.update!(external_metadata: { "main_ci_episode" => state.episode_key })
    allow(client).to receive_messages(default_branch_head: { branch: "main", sha: "a" * 40 }, full_verification_runs: [ {
      id: 1, run_attempt: 1, path: ".github/workflows/ci.yml", event: "pull_request", head_sha: head, status: "completed", conclusion: "success"
    } ])

    AgentRun.cache do
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(true)
      AgentRun.connection_pool.with_connection do |connection|
        connection.raw_connection.exec_params("UPDATE agent_runs SET result_commit_sha = $1 WHERE id = $2", [ "c" * 40, run.id ])
      end
      expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    end
  end

  # @spec MAIN-CI-005 MAIN-CI-007
  it "fails closed before initialization and for ordinary PRs during an episode" do
    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
    create(:agent_run, project: project)
    MainCiState.create!(project: project, account: project.account, status: "failing", episode_key: SecureRandom.uuid)
    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
  end

  # @spec MAIN-CI-005
  it "admits only the recorded repair PR's exact head after full verification" do
    run = create(:agent_run, :completed, project: project, pull_request_number: 42, result_commit_sha: head)
    state = MainCiState.create!(project: project, account: project.account, status: "repair_queued",
      repair_run: run, episode_key: SecureRandom.uuid)
    run.update!(external_metadata: { "main_ci_episode" => state.episode_key })
    allow(client).to receive_messages(default_branch_head: { branch: "main", sha: "a" * 40 }, full_verification_runs: [ { id: 1, run_attempt: 1, path: ".github/workflows/ci.yml",
      event: "pull_request", head_sha: head, status: "completed", conclusion: "success" } ])
    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(true)
    expect(described_class.allowed?(project: project, number: 42, head_sha: "c" * 40, client: client)).to be(false)
  end

  # @spec MAIN-CI-005 MAIN-CI-009
  it "rejects a recorded repair PR retargeted away from the current default branch" do
    run = create(:agent_run, :completed, project: project, pull_request_number: 42, result_commit_sha: head)
    state = MainCiState.create!(project: project, account: project.account, status: "repair_queued", repair_run: run, episode_key: SecureRandom.uuid)
    run.update!(external_metadata: { "main_ci_episode" => state.episode_key })
    allow(client).to receive_messages(default_branch_head: { branch: "main", sha: "a" * 40 },
      pull_request_ci_context: { head: head, base: "a" * 40, base_ref: "release", default_branch: "main", default_sha: "a" * 40 },
      full_verification_runs: [ { id: 1, run_attempt: 1, path: ".github/workflows/ci.yml", event: "pull_request", head_sha: head, status: "completed", conclusion: "success" } ])
    expect(described_class.allowed?(project: project, number: 42, head_sha: head, client: client)).to be(false)
  end

  # @spec MAIN-CI-005
  it "enforces the stop at the provider merge boundary even without a local PR record" do
    adapter = Automation::Providers::Github::RepositoryProvider.new(project, client: client)
    expect(client).not_to receive(:merge_pull_request)
    expect do
      adapter.merge_pull_request(repo: project.full_name, number: 42, method: :squash, expected_head_sha: head)
    end.to raise_error(Automation::Providers::RepositoryProvider::ProviderError, /main CI recovery/)
  end

  # @spec MAIN-CI-005 MAIN-CI-006
  it "rechecks healthy main coverage and rejects an advanced tip at the final boundary" do
    MainCiState.create!(project: project, account: project.account, status: "healthy", verified_sha: head)
    result = { id: 1, run_attempt: 1, path: ".github/workflows/ci.yml", event: "push", head_branch: "main",
      head_sha: head, status: "completed", conclusion: "success" }
    allow(client).to receive_messages(default_branch_head: { branch: "main", sha: head }, full_verification_runs: [ result ])
    expect(described_class.allowed?(project: project, number: 99, head_sha: head, client: client)).to be(true)
    allow(client).to receive(:full_verification_runs).and_return([ result.merge(conclusion: "failure") ])
    expect(described_class.allowed?(project: project, number: 99, head_sha: head, client: client)).to be(false)
    allow(client).to receive(:full_verification_runs).and_return([ result ])
    allow(client).to receive(:default_branch_head).and_return({ branch: "main", sha: head }, { branch: "main", sha: "c" * 40 })
    expect(described_class.allowed?(project: project, number: 99, head_sha: head, client: client)).to be(false)
  end
end
