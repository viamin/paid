# frozen_string_literal: true

require "rails_helper"

# @spec AUTO-MERGE-010 AUTO-MERGE-011 AUTO-MERGE-013 AUTO-MERGE-015
RSpec.describe ConflictRepairs::AssessScope do
  before do
    allow(ProjectWorkflowManager).to receive(:start_polling)
    configure_llm_routing(project: agent_run.project)
  end

  after { Current.user = nil }

  let(:agent_run) { create(:agent_run, :running, custom_prompt: "Resolve the merge conflict without broadening the PR") }

  it "accepts a model-classified base import whose result differs from the integration base" do
    allow_assessment(approved: true, base_imported_paths: [ "app/shared.rb" ], repair_authored_paths: [])

    result = assess(
      pre_run_tree: { "app/shared.rb" => "blob-pre" },
      integration_base_tree: { "app/shared.rb" => "blob-base" },
      result_tree: { "app/shared.rb" => "blob-repair" },
      repair_files: [ file("app/shared.rb", patch: "@@ repair") ]
    )

    expect(result).to have_attributes(status: "approved", base_imported_paths: [ "app/shared.rb" ], repair_authored_paths: [])
  end

  it "does not make a small repair unavailable when verified main churn exceeds the inventory budget" do
    imports = Array.new(500) { |index| "docs/import-#{index}-#{'x' * 80}.md" }
    pre_run_tree = {}
    integration_base_tree = imports.to_h { |path| [ path, "base-#{path}" ] }.merge("app/repair.rb" => "base-repair")
    result_tree = integration_base_tree.merge("app/repair.rb" => "repair-blob")
    allow_assessment(approved: true, base_imported_paths: [], repair_authored_paths: [ "app/repair.rb" ])

    result = assess(pre_run_tree:, integration_base_tree:, result_tree:,
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "approved", base_imported_paths: imports.sort,
      repair_authored_paths: [ "app/repair.rb" ])
  end

  it "requires classification for a path absent from both integration and result trees" do
    allow_assessment(approved: true, base_imported_paths: [ "app/old.rb" ], repair_authored_paths: [])

    result = assess(pre_run_tree: { "app/old.rb" => "old" }, integration_base_tree: { "app/new.rb" => "new" },
      result_tree: { "app/new.rb" => "new" }, repair_files: [])

    expect(result).to have_attributes(status: "approved", base_imported_paths: [ "app/new.rb", "app/old.rb" ], repair_authored_paths: [])
  end

  it "requires classification for a repair that changes only a file mode" do
    regular_file = { sha: "deploy-blob", mode: "100644" }
    executable_file = { sha: "deploy-blob", mode: "100755" }
    allow_assessment(approved: true, base_imported_paths: [], repair_authored_paths: [ "bin/deploy" ])

    result = assess(pre_run_tree: { "bin/deploy" => regular_file },
      integration_base_tree: { "bin/deploy" => regular_file }, result_tree: { "bin/deploy" => executable_file },
      repair_files: [ file("bin/deploy") ])

    expect(result).to have_attributes(status: "approved", repair_authored_paths: [ "bin/deploy" ])
  end

  context "with an eligible verification fallback" do
    let(:owner) { agent_run.project.effective_owner }
    let(:primary) { owner.runners.kept_only.find_by!(runner_key: "claude") }
    let(:fallback) do
      create(:runner, user: owner, runner_key: "codex",
        tier_models: { "mid" => { "model_id" => "runner-mid", "provider_id" => 17 } })
    end

    before do
      create(:llm_model, :openai, model_id: "runner-mid", tier: "mid")
      owner.settings.update!(fallback_enabled: true, fallback_runners: [ fallback.routing_key ])
      agent_run.update!(runner: primary)
      create(:runner_credential, runner: fallback, account: agent_run.project.account)
    end

    # @spec AUTO-MERGE-011
    it "reserves part of the remaining request budget for an eligible alternative" do
      allow(Llm::Request).to receive(:call).and_return(instance_double(AgentHarness::Response, success?: false))
      assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/models/provider.rb" => "repair" },
        repair_files: [ file("app/models/provider.rb", patch: "@@ repair") ], timeout: 24)

      expect(Llm::Request).to have_received(:call).with(hash_including(
        timeout: 24, per_runner_timeout: 12, fallback_runner_identifiers: [ fallback.routing_key ]))
    end

    # @spec AUTO-MERGE-011
    it "uses the fallback verdict when the primary times out" do
      output = { approved: true, explanation: "In scope", base_imported_paths: [],
        repair_authored_paths: [ "app/models/provider.rb" ] }.to_json
      allow(AgentHarness.conductor).to receive(:execute_direct).with(anything, hash_including(provider: :claude))
        .and_raise(AgentHarness::TimeoutError, "primary timeout")
      allow(AgentHarness.conductor).to receive(:execute_direct).with(anything, hash_including(provider: :codex))
        .and_return(response(output))

      result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/models/provider.rb" => "repair" },
        repair_files: [ file("app/models/provider.rb", patch: "@@ repair") ], timeout: 24)

      expect(result).to have_attributes(status: "approved", repair_authored_paths: [ "app/models/provider.rb" ])
    end

    # @spec AUTO-MERGE-011
    it "uses a second verifier for malformed output but respects a valid rejection" do
      allow(AgentHarness.conductor).to receive(:execute_direct).with(anything, hash_including(provider: :claude))
        .and_return(response("not a scope verdict"))
      output = { approved: false, explanation: "Out of scope", base_imported_paths: [],
        repair_authored_paths: [ "app/models/provider.rb" ] }.to_json
      allow(AgentHarness.conductor).to receive(:execute_direct).with(anything, hash_including(provider: :codex))
        .and_return(response(output))

      result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/models/provider.rb" => "repair" },
        repair_files: [ file("app/models/provider.rb", patch: "@@ repair") ], timeout: 24)

      expect(result).to have_attributes(status: "rejected", explanation: "Out of scope")
      expect(AgentHarness.conductor).to have_received(:execute_direct).twice
    end

    # @spec AUTO-MERGE-011
    it "keeps the full budget for a selected-only repair" do
      agent_run.update!(external_metadata: { "runner_selection_mode" => "selected_only" })
      allow(Llm::Request).to receive(:call).and_return(instance_double(AgentHarness::Response, success?: false))
      assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/models/provider.rb" => "repair" },
        repair_files: [ file("app/models/provider.rb", patch: "@@ repair") ], timeout: 24)

      expect(Llm::Request).to have_received(:call).with(prompt: anything, agent_run:, timeout: 24)
    end
  end

  it "preserves an out-of-scope assessment as rejected" do
    allow_assessment(approved: false, base_imported_paths: [ "docs/base.md" ], repair_authored_paths: [ "app/models/provider.rb" ])

    result = assess(pre_run_tree: {}, integration_base_tree: { "docs/base.md" => "base" },
      result_tree: { "docs/base.md" => "base", "app/models/provider.rb" => "repair" },
      repair_files: [ file("app/models/provider.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "rejected", explanation: "Assessment explanation")
  end

  it "fails closed when the repair-side comparison reaches GitHub's file cap" do
    repair_files = Array.new(described_class::MAX_COMPARE_FILES) { |index| file("app/#{index}.rb") }
    expect(AgentHarness.conductor).not_to receive(:execute_direct)

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: {}, repair_files:)

    expect(result).to have_attributes(status: "unavailable", explanation: "Repair comparison may be truncated",
      failure_category: "deterministic_incomplete")
  end

  it "fails closed when repair-side path evidence cannot fit the bounded budget" do
    paths = Array.new(200) { |index| "app/generated/widget_#{index}.rb" }
    expect(AgentHarness.conductor).not_to receive(:execute_direct)

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: paths.to_h { |path| [ path, path ] },
      repair_files: paths.map { |path| file(path, patch: "+#{'y' * 500}") })

    expect(result).to have_attributes(status: "unavailable", failure_category: "deterministic_incomplete")
    expect(result.explanation).to include("input evidence was incomplete")
  end

  it "rejects malformed and incomplete classifications" do
    allow_assessment(approved: true, base_imported_paths: [], repair_authored_paths: [])

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  it "rejects a repair-authored claim for a mechanically verified base import" do
    allow_assessment(approved: true, base_imported_paths: [], repair_authored_paths: [ "app/import.rb" ])

    result = assess(pre_run_tree: {}, integration_base_tree: { "app/import.rb" => "base" },
      result_tree: { "app/import.rb" => "base" }, repair_files: [])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  it "rejects a base-import claim outside the tree-derived base-import range" do
    allow_assessment(approved: true, base_imported_paths: [ "app/repair.rb" ], repair_authored_paths: [])

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  [ nil, "app/repair.rb", [ nil ], [ "" ], [ false ], [ 123 ], [ {} ] ].each do |malformed|
    it "rejects malformed base-import paths #{malformed.inspect}" do
      allow_assessment(approved: true, base_imported_paths: malformed, repair_authored_paths: [ "app/repair.rb" ])

      result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
        repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

      expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
    end
  end

  it "rejects malformed JSON from the harness" do
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response("not JSON"))

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  it "rejects a non-boolean approval value" do
    output = { approved: "true", explanation: "Assessment explanation", base_imported_paths: [], repair_authored_paths: [ "app/repair.rb" ] }.to_json
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response(output))

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  describe "typed unavailable failures" do
    # @spec AUTO-MERGE-022
    {
      "missing_managed_credential" => [ "unavailable_credentials", "runner #42", "managed credential is unavailable" ],
      "unavailable" => [ "unsupported_route", "runner #42", "route is unsupported or unavailable" ],
      "privacy_policy" => [ "policy_exclusion", "runner #42", "route is excluded by policy" ],
      nil => [ "invalid_configuration", "no eligible assessment runner", "configuration is invalid" ]
    }.each do |skip_reason, (category, runner, reason)|
      it "diagnoses #{skip_reason || 'untraced'} configuration failures without retaining secrets" do
        error = AgentHarness::ConfigurationError.new("token=super-secret invalid configuration")
        attempts = skip_reason ? [ { runner_id: 42, outcome: "skipped", skip_reason: } ] : []
        allow(Llm::Request).to receive(:call).and_raise(error)
        allow(Llm::Request).to receive(:attempt_trace_for).with(error).and_return(attempts:)

        result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
          repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

        expect(result).to have_attributes(status: "unavailable", failure_category: category)
        expect(result.explanation).to include(runner, reason)
        expect(result.explanation).not_to include("super-secret", "token=")
      end
    end

    # @spec AUTO-MERGE-022
    it "diagnoses the re-raised attempt rather than a later skipped fallback" do
      error = AgentHarness::ConfigurationError.new("missing credential")
      trace = { selected_attempt_ordinal: 1, attempts: [
        { ordinal: 1, runner_id: 42, outcome: "failed", skip_reason: "missing_managed_credential" },
        { ordinal: 2, runner_id: 7, outcome: "skipped", skip_reason: "privacy_policy" }
      ] }
      allow(Llm::Request).to receive(:call).and_raise(error)
      allow(Llm::Request).to receive(:attempt_trace_for).with(error).and_return(trace)

      result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
        repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

      expect(result).to have_attributes(status: "unavailable", failure_category: "unavailable_credentials")
      expect(result.explanation).to include("runner #42", "managed credential is unavailable")
    end

    [
      [ AgentHarness::TimeoutError, "transient_harness_timeout" ],
      [ AgentHarness::RateLimitError, "transient_provider" ],
      [ AgentHarness::AuthenticationError, "authentication_failure" ],
      [ AgentHarness::ConfigurationError, "invalid_configuration" ],
      [ AgentHarness::Error, "deterministic_unavailable" ]
    ].each do |error_class, category|
      it "retains the machine category for #{error_class}" do # @spec AUTO-MERGE-015
        allow(Llm::Request).to receive(:call).and_raise(error_class.new("untrusted failure text"))

        result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
          repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

        expect(result).to have_attributes(status: "unavailable", failure_category: category)
      end
    end
  end

  it "refuses to call the harness when the enclosing budget is exhausted" do
    expect(AgentHarness.conductor).not_to receive(:execute_direct)

    result = described_class.call(agent_run:, repair_comparison: { files: [] }, pre_run_tree: {}, integration_base_tree: {},
      result_tree: {}, timeout: 0)

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment exceeded the enclosing activity deadline")
  end

  def assess(pre_run_tree:, integration_base_tree:, result_tree:, repair_files:, timeout: described_class::TIMEOUT)
    described_class.call(agent_run:, repair_comparison: { files: repair_files }, pre_run_tree:, integration_base_tree:, result_tree:, timeout:)
  end

  def allow_assessment(approved:, base_imported_paths:, repair_authored_paths:)
    output = { approved:, explanation: "Assessment explanation", base_imported_paths:, repair_authored_paths: }.to_json
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response(output))
  end

  def response(output)
    instance_double(AgentHarness::Response, success?: true, output:)
  end

  def file(filename, patch: nil)
    { filename:, patch:, status: "modified", additions: 1, deletions: 1 }
  end
end
