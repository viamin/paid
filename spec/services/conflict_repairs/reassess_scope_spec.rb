# frozen_string_literal: true

require "ostruct"
require "rails_helper"

# @spec AUTO-MERGE-011
RSpec.describe ConflictRepairs::ReassessScope do
  let(:project) { create(:project) }
  let(:requester) { create(:user, :member, account: project.account) }
  let(:issue) { create(:issue, :pull_request, project:, github_number: 42) }
  let(:run) do
    create(:agent_run, :automatic, :failed, project:, issue:, goal: "create_pr", focus: "merge_conflict",
      source_pull_request_number: 42, result_commit_sha: "result-sha",
      external_metadata: { "pre_run_head_sha" => "pre-sha", "conflict_repair_scope_assessment" => { "status" => "unavailable" } })
  end
  let(:client) { instance_double(GithubClient) }

  before do
    allow(project).to receive(:client).and_return(client)
    allow(CostBudgets::Check).to receive(:call).and_return({ allowed: true })
    allow(client).to receive(:pull_request_ref_oids).with(project.full_name, 42)
      .and_return({ head: "result-sha", base: "base-sha" })
    allow(client).to receive(:compare_summary).and_return({ files: [] })
  end

  context "with a capped base comparison and a complete narrow result" do
    let(:client) { GithubClient.new(token: "test-token", health_endpoint: GithubHealthState::DEFAULT_ENDPOINT) }
    let(:base_files) { 300.times.map { |index| { filename: "base_#{index}.rb", sha: "c" * 40 } } }
    let(:result_files) do
      [ { filename: "import.rb", sha: "d" * 40, status: "renamed", previous_filename: "old.rb" },
        { filename: "repair.rb", sha: "e" * 40, status: "modified", patch: "+bounded repair" } ]
    end
    let(:before_entries) do
      %w[import.rb repair.rb].map { |path| { path: path, mode: "100644", type: "blob", sha: "c" * 40 } }
    end
    let(:after_entries) do
      [ { path: "import.rb", mode: "100644", type: "blob", sha: "d" * 40 },
        { path: "repair.rb", mode: "100644", type: "blob", sha: "c" * 40 } ]
    end
    let(:response) do
      instance_double(AgentHarness::Response, success?: true, output: {
        approved: true, explanation: "bounded repair", base_imported_paths: [ "import.rb" ], repair_authored_paths: [ "repair.rb" ]
      }.to_json)
    end

    before do
      run.update!(result_commit_sha: "f" * 40,
        external_metadata: run.external_metadata.merge("pre_run_head_sha" => "a" * 40))
      allow(client).to receive(:pull_request_ref_oids).and_return({ head: "f" * 40, base: "b" * 40 })
      allow(client).to receive(:compare_summary).with(project.full_name, "a" * 40, "b" * 40).and_return({ files: base_files })
      allow(client).to receive(:compare_summary).with(project.full_name, "a" * 40, "f" * 40).and_return({ files: result_files })
      allow(Llm::Request).to receive(:call).and_return(response)
      stub_request(:get, "https://api.github.com/repos/#{project.full_name}/git/trees/#{'a' * 40}")
        .with(query: { recursive: "true" })
        .to_return { { status: 200, body: { truncated: false, tree: before_entries }.to_json,
          headers: { "Content-Type" => "application/json" } } }
      stub_request(:get, "https://api.github.com/repos/#{project.full_name}/git/trees/#{'b' * 40}")
        .with(query: { recursive: "true" })
        .to_return { { status: 200, body: { truncated: false, tree: after_entries }.to_json,
          headers: { "Content-Type" => "application/json" } } }
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-013 AUTO-MERGE-017
    it "assesses every result path with exact base blobs while preserving the producer" do
      original = run.attributes.slice("status", "result_commit_sha", "external_metadata")

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence).to have_attributes(status: "approved", integration_base_sha: "b" * 40)
      expect(run.reload.attributes.slice(*original.keys)).to eq(original)
      expect(Llm::Request).to have_received(:call).with(hash_including(
        prompt: a_string_including("import.rb [verified-base-import]", "repair.rb [authored-candidate]")))
    end

    # @spec AUTO-MERGE-013
    it "preserves renamed result provenance when the matching base blob is unverified" do
      after_entries.first[:sha] = "1" * 40
      allow(Llm::Request).to receive(:call).and_return(instance_double(AgentHarness::Response, success?: true,
        output: { approved: false, explanation: "needs correction", base_imported_paths: [ "import.rb" ],
          repair_authored_paths: %w[import.rb repair.rb] }.to_json))

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence.status).to eq("rejected")
      expect(Llm::Request).to have_received(:call).with(hash_including(prompt: a_string_including("old.rb", "import.rb")))
    end

    # @spec AUTO-MERGE-013
    it "retains absent-before additions as base imports only when blobs match" do
      before_entries.reject! { |entry| entry[:path] == "import.rb" }

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence.status).to eq("approved")
    end

    # @spec AUTO-MERGE-013
    it "retains deleted base paths without confusing absence with provider failure" do
      after_entries.reject! { |entry| entry[:path] == "import.rb" }
      result_files.first.merge!(sha: "c" * 40, status: "removed", previous_filename: "")

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence.status).to eq("approved")
    end

    # @spec AUTO-MERGE-013
    it "does not invent base provenance for unchanged or missing paths" do
      after_entries.first[:sha] = "c" * 40

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence.status).to eq("unavailable")
      expect(Llm::Request).to have_received(:call).with(hash_including(prompt: a_string_including("import.rb [authored-candidate]")))
    end

    # @spec AUTO-MERGE-013
    it "detects a mode-only base change without dropping its result path" do
      after_entries.first.merge!(sha: "c" * 40, mode: "100755")
      result_files.first[:sha] = "c" * 40

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence.status).to eq("approved")
    end

    {
      "truncated tree" => { truncated: true, tree: [] },
      "missing completeness marker" => { tree: [] },
      "missing inventory" => { truncated: false },
      "duplicate path" => { truncated: false, tree: [ { path: "x", mode: "100644", type: "blob", sha: "c" * 40 } ] * 2 },
      "invalid blob" => { truncated: false, tree: [ { path: "import.rb", mode: "100644", type: "blob", sha: "unknown" } ] },
      "invalid mode" => { truncated: false, tree: [ { path: "import.rb", mode: "unknown", type: "blob", sha: "c" * 40 } ] },
      "invalid entry" => { truncated: false, tree: [ nil ] }
    }.each do |reason, payload|
      # @spec AUTO-MERGE-011 AUTO-MERGE-013
      it "keeps unavailable evidence for #{reason} before semantic work" do
        stub_request(:get, "https://api.github.com/repos/#{project.full_name}/git/trees/#{'b' * 40}")
          .with(query: { recursive: "true" })
          .to_return(status: 200, body: payload.to_json, headers: { "Content-Type" => "application/json" })

        result = described_class.call(agent_run: run, requested_by: requester)

        expect(result.evidence.status).to eq("unavailable")
        expect(Llm::Request).not_to have_received(:call)
      end
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-013
    it "does not project or infer a capped result inventory" do
      result_files.concat(298.times.map { |index| { filename: "result_#{index}.rb", sha: "e" * 40 } })

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence.status).to eq("unavailable")
      expect(WebMock).not_to have_requested(:get, /git\/trees/)
      expect(Llm::Request).not_to have_received(:call)
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-013
    it "does not treat a provider failure as an empty tree" do
      stub_request(:get, "https://api.github.com/repos/#{project.full_name}/git/trees/#{'b' * 40}")
        .with(query: { recursive: "true" }).to_return(status: 404)

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence.status).to eq("unavailable")
      expect(Llm::Request).not_to have_received(:call)
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-013 AUTO-MERGE-017
    it "keeps the scope stop when the range changes during projection" do
      allow(client).to receive(:pull_request_ref_oids).and_return(
        { head: "f" * 40, base: "b" * 40 }, { head: "f" * 40, base: "2" * 40 })

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence).to have_attributes(status: "unavailable", integration_base_sha: "2" * 40)
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-013
    it "charges tree projection to the existing deadline instead of renewing semantic time" do
      elapsed = 0.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { elapsed }
      allow(client).to receive(:tree).and_wrap_original do |original, *args, **kwargs|
        elapsed += 20.5
        original.call(*args, **kwargs)
      end

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence.status).to eq("unavailable")
      expect(result.reason).to eq("transient_harness_timeout")
      expect(Llm::Request).not_to have_received(:call)
    end

    context "with a recorded unavailable import base" do
      before do
        run.update!(external_metadata: run.external_metadata.merge("conflict_repair_scope_assessment" => {
          "status" => "unavailable", "base_sha" => "a" * 40, "head_sha" => "f" * 40, "integration_base_sha" => "3" * 40
        }))
        after_entries.first[:sha] = "1" * 40
        %w[b f].each do |ref|
          stub_request(:get, "https://api.github.com/repos/#{project.full_name}/compare/#{'3' * 40}...#{ref * 40}")
            .to_return(status: 200, body: { status: "ahead", merge_base_commit: { sha: "3" * 40 }, files: [] }.to_json,
              headers: { "Content-Type" => "application/json" })
        end
        stub_request(:get, "https://api.github.com/repos/#{project.full_name}/git/trees/#{'3' * 40}")
          .with(query: { recursive: "true" })
          .to_return(status: 200, body: { truncated: false, tree: [
            { path: "import.rb", mode: "100644", type: "blob", sha: "d" * 40 },
            { path: "repair.rb", mode: "100644", type: "blob", sha: "c" * 40 }
          ] }.to_json, headers: { "Content-Type" => "application/json" })
      end

      # @spec AUTO-MERGE-011 AUTO-MERGE-013 AUTO-MERGE-017
      it "proves historical imports without substituting a stale integration-base identity" do
        original = run.attributes.slice("status", "result_commit_sha", "external_metadata")

        result = described_class.call(agent_run: run, requested_by: requester)

        expect(result.evidence).to have_attributes(status: "approved", integration_base_sha: "b" * 40)
        expect(run.reload.attributes.slice(*original.keys)).to eq(original)
        expect(Llm::Request).to have_received(:call).with(hash_including(prompt: a_string_including(
          "import.rb [verified-base-import]", "3" * 40, "b" * 40)))
      end

      %w[b f].each do |ref|
        # @spec AUTO-MERGE-011 AUTO-MERGE-013 AUTO-MERGE-017
        it "refuses an import base that is not an ancestor of #{ref}" do
          stub_request(:get, "https://api.github.com/repos/#{project.full_name}/compare/#{'3' * 40}...#{ref * 40}")
            .to_return(status: 200, body: { status: "diverged", merge_base_commit: { sha: "4" * 40 }, files: [] }.to_json,
              headers: { "Content-Type" => "application/json" })

          result = described_class.call(agent_run: run, requested_by: requester)

          expect(result.evidence.status).to eq("unavailable")
          expect(Llm::Request).not_to have_received(:call)
        end
      end

      # @spec AUTO-MERGE-011 AUTO-MERGE-013
      it "retains the stop when historical ancestry cannot be verified" do
        stub_request(:get, "https://api.github.com/repos/#{project.full_name}/compare/#{'3' * 40}...#{'b' * 40}")
          .to_return(status: 404)

        result = described_class.call(agent_run: run, requested_by: requester)

        expect(result.evidence.status).to eq("unavailable")
        expect(Llm::Request).not_to have_received(:call)
      end

      # @spec AUTO-MERGE-011 AUTO-MERGE-013
      it "does not reuse the first ancestry response when the second is malformed" do
        stub_request(:get, "https://api.github.com/repos/#{project.full_name}/compare/#{'3' * 40}...#{'f' * 40}")
          .to_return(status: 200, body: [].to_json, headers: { "Content-Type" => "application/json" })

        result = described_class.call(agent_run: run, requested_by: requester)

        expect(result.evidence.status).to eq("unavailable")
        expect(Llm::Request).not_to have_received(:call)
      end

      # @spec AUTO-MERGE-011 AUTO-MERGE-013
      it "refuses a truncated historical tree without falling back toward approval" do
        stub_request(:get, "https://api.github.com/repos/#{project.full_name}/git/trees/#{'3' * 40}")
          .with(query: { recursive: "true" })
          .to_return(status: 200, body: { truncated: true, tree: [] }.to_json,
            headers: { "Content-Type" => "application/json" })

        result = described_class.call(agent_run: run, requested_by: requester)

        expect(result.evidence.status).to eq("unavailable")
        expect(Llm::Request).not_to have_received(:call)
      end

      # @spec AUTO-MERGE-011 AUTO-MERGE-013
      it "does not reuse historical provenance with a mismatched original result" do
        assessment = run.external_metadata.fetch("conflict_repair_scope_assessment").merge("head_sha" => "4" * 40)
        run.update!(external_metadata: run.external_metadata.merge("conflict_repair_scope_assessment" => assessment))

        result = described_class.call(agent_run: run, requested_by: requester)

        expect(result.evidence.status).to eq("unavailable")
        expect(WebMock).not_to have_requested(:get, %r{/compare/#{'3' * 40}})
      end

      # @spec AUTO-MERGE-011 AUTO-MERGE-013
      it "does not use historical imports to retry a substantive rejection toward approval" do
        assessment = run.external_metadata.fetch("conflict_repair_scope_assessment").merge("status" => "rejected")
        run.update!(external_metadata: run.external_metadata.merge("conflict_repair_scope_assessment" => assessment))

        result = described_class.call(agent_run: run, requested_by: requester)

        expect(result.evidence.status).to eq("unavailable")
        expect(WebMock).not_to have_requested(:get, %r{/compare/#{'3' * 40}})
      end

      # @spec AUTO-MERGE-011 AUTO-MERGE-013
      it "charges ancestry reads to the original deadline before tree or semantic work" do
        elapsed = 0.0
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { elapsed }
        allow(client).to receive(:compare).and_wrap_original do |original, *args|
          elapsed += 20.5
          original.call(*args)
        end

        result = described_class.call(agent_run: run, requested_by: requester)

        expect(result.evidence.status).to eq("unavailable")
        expect(result.reason).to eq("transient_harness_timeout")
        expect(Llm::Request).not_to have_received(:call)
        expect(WebMock).not_to have_requested(:get, /git\/trees/)
      end
    end
  end

  context "with uncached range identities" do
    before do
      allow(client).to receive(:pull_request).and_return(
        OpenStruct.new(head: OpenStruct.new(sha: "result-sha"), base: OpenStruct.new(sha: "base-sha")))
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
        ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair",
          base_imported_paths: [], repair_authored_paths: []))
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-017
    it "compares the current base when normalized PR metadata is stale" do
      allow(client).to receive(:pull_request_ref_oids).and_return({ head: "result-sha", base: "current-base" })

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(client).to have_received(:pull_request_ref_oids).with(project.full_name, 42).twice
      expect(client).to have_received(:compare_summary).with(project.full_name, "pre-sha", "current-base")
      expect(result.evidence).to have_attributes(status: "approved", integration_base_sha: "current-base")
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-017
    it "refuses semantic work when current HEAD differs from the immutable producer" do
      allow(client).to receive(:pull_request_ref_oids).and_return({ head: "new-head", base: "base-sha" })

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(ConflictRepairs::AssessScope).not_to have_received(:call)
      expect(result.evidence.status).to eq("unavailable")
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-017
    it "does not reuse an approval for a stale normalized integration base" do
      previous = ConflictRepairScopeEvidence.create!(agent_run: run, account: project.account, project:, issue:,
        requested_by: requester, pre_run_sha: "pre-sha", integration_base_sha: "base-sha",
        result_sha: "result-sha", provider_head_sha: "result-sha", status: "approved", explanation: "old range",
        base_imported_paths: [], repair_authored_paths: [])
      allow(client).to receive(:pull_request_ref_oids).and_return({ head: "result-sha", base: "current-base" })

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence).not_to eq(previous)
      expect(result.evidence.integration_base_sha).to eq("current-base")
      expect(ConflictRepairs::AssessScope).to have_received(:call).once
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-017
    it "retains the scope stop when current refs are unavailable" do
      allow(client).to receive(:pull_request_ref_oids).and_return(nil)

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(ConflictRepairs::AssessScope).not_to have_received(:call)
      expect(result.evidence.status).to eq("unavailable")
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-017
    it "rejects a moved current range even when both normalized responses agree" do
      allow(client).to receive(:pull_request_ref_oids).and_return(
        { head: "result-sha", base: "base-sha" }, { head: "result-sha", base: "moved-base" })

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence).to have_attributes(status: "unavailable", integration_base_sha: "moved-base")
    end
  end

  context "with one assessment deadline" do
    # @spec AUTO-MERGE-011 AUTO-MERGE-015
    it "deducts comparison time and reserves publication before semantic work" do
      elapsed = 0.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { elapsed }
      allow(client).to receive(:compare_summary) { elapsed += 5; { files: [] } }
      expect(ConflictRepairs::AssessScope).to receive(:call).with(
        agent_run: run, base_comparison: { files: [] }, result_comparison: { files: [] }, timeout: 30.0, deadline: 40.0).and_return(
          ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair",
            base_imported_paths: [], repair_authored_paths: []))

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence).to have_attributes(status: "approved", integration_base_sha: "base-sha")
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-015
    it "does not renew semantic authority after comparisons consume the work budget" do
      elapsed = 0.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { elapsed }
      allow(client).to receive(:compare_summary) { elapsed += 20; { files: [] } }
      expect(ConflictRepairs::AssessScope).not_to receive(:call)

      result = described_class.call(agent_run: run, requested_by: requester)

      expect(result.evidence).to have_attributes(status: "unavailable")
      expect(result.reason).to eq("transient_harness_timeout")
      expect(run.reload.status).to eq("failed")
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-015
    it "bounds a stalled comparison even when its adapter rescues ordinary errors" do
      stub_const("ConflictRepairs::ReassessScope::TIMEOUT", 2)
      swallowed_abort = false
      allow(client).to receive(:compare_summary) do
        Queue.new.pop
      rescue StandardError
        swallowed_abort = true
        Queue.new.pop
      end
      expect(ConflictRepairs::AssessScope).not_to receive(:call)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      result = Timeout.timeout(5, Class.new(Exception)) do
        described_class.call(agent_run: run, requested_by: requester)
      end

      expect(result.evidence).to have_attributes(status: "unavailable")
      expect(swallowed_abort).to be(false)
      expect(result.evidence.explanation).to include("phase: base_comparison")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 4
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-015
    it "retains the expired semantic phase in durable unavailable evidence" do
      stub_const("ConflictRepairs::ReassessScope::TIMEOUT", 2)
      allow(ConflictRepairs::AssessScope).to receive(:call) { Queue.new.pop }

      result = Timeout.timeout(5, Class.new(Exception)) do
        described_class.call(agent_run: run, requested_by: requester)
      end

      expect(result.evidence).to have_attributes(status: "unavailable")
      expect(result.evidence.explanation).to include("phase: semantic")
      expect(result.reason).to eq("transient_harness_timeout")
      expect(run.reload.status).to eq("failed")
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-015
    it "does not publish approval when immutable publication stalls" do
      stub_const("ConflictRepairs::ReassessScope::TIMEOUT", 2)
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
        ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair",
          base_imported_paths: [], repair_authored_paths: []))
      allow(ConflictRepairScopeEvidence).to receive(:create_or_find_by!) { Queue.new.pop }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect {
        Timeout.timeout(5, Class.new(Exception)) { described_class.call(agent_run: run, requested_by: requester) }
      }.to raise_error(AgentHarness::TimeoutError, /phase: publication/)

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 4
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-015
    it "bounds cleanup after semantic work has already timed out" do
      stub_const("ConflictRepairs::ReassessScope::TIMEOUT", 2)
      allow(ConflictRepairs::AssessScope).to receive(:call) do
        Queue.new.pop
      ensure
        Queue.new.pop
      end
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect {
        Timeout.timeout(5, Class.new(Exception)) { described_class.call(agent_run: run, requested_by: requester) }
      }.to raise_error(AgentHarness::TimeoutError, /phase: semantic/)

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 4
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
    end

    # @spec AUTO-MERGE-011 AUTO-MERGE-015
    it "preserves an enclosing job abort instead of converting it to semantic evidence" do
      abort = ApplicationJob::PerformTimeoutError.new("enclosing job exhausted")
      allow(client).to receive(:compare_summary).and_raise(abort)
      expect(ConflictRepairs::AssessScope).not_to receive(:call)

      expect { described_class.call(agent_run: run, requested_by: requester) }.to raise_error { |error| expect(error).to equal(abort) }
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
    end
  end

  it "records fresh approved evidence without changing the failed producer" do
    allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
      ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair", base_imported_paths: [], repair_authored_paths: []))

    result = described_class.call(agent_run: run, requested_by: requester)

    expect(result).to be_accepted
    expect(result.evidence).to have_attributes(pre_run_sha: "pre-sha", integration_base_sha: "base-sha", result_sha: "result-sha", provider_head_sha: "result-sha", status: "approved")
    expect(run.reload).to have_attributes(status: "failed", result_commit_sha: "result-sha")
  end

  it "records unavailable evidence and does not call the harness when the provider head is stale" do
    allow(client).to receive(:pull_request_ref_oids).and_return({ head: "new-head", base: "base-sha" })
    expect(ConflictRepairs::AssessScope).not_to receive(:call)

    result = described_class.call(agent_run: run, requested_by: requester)

    expect(result.evidence).to have_attributes(status: "unavailable", provider_head_sha: "new-head")
  end

  it "returns the same unavailable evidence for repeated stale-head requests" do
    stale_refs = { head: "new-head", base: "base-sha" }
    allow(client).to receive(:pull_request_ref_oids).and_return(stale_refs)

    first = described_class.call(agent_run: run, requested_by: requester)
    second = described_class.call(agent_run: run, requested_by: requester)

    expect(second.evidence).to eq(first.evidence)
    expect(ConflictRepairScopeEvidence.where(agent_run: run, status: "unavailable").count).to eq(1)
  end

  it "returns the same unavailable evidence across repeated provider failures" do
    allow(client).to receive(:pull_request_ref_oids).and_raise(GithubClient::Error, "provider unavailable")

    first = described_class.call(agent_run: run, requested_by: requester)
    second = described_class.call(agent_run: run, requested_by: requester)

    expect(second.evidence).to eq(first.evidence)
    expect(ConflictRepairScopeEvidence.where(agent_run: run, status: "unavailable").count).to eq(1)
  end

  it "reassesses current-head unavailable evidence after the provider recovers" do
    unavailable = ConflictRepairScopeEvidence.create!(agent_run: run, account: project.account, project:, issue:, requested_by: requester,
      pre_run_sha: "pre-sha", integration_base_sha: "base-sha", result_sha: "result-sha", provider_head_sha: "result-sha",
      status: "unavailable", explanation: "provider unavailable", base_imported_paths: [], repair_authored_paths: [])
    allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
      ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair", base_imported_paths: [], repair_authored_paths: []))

    result = described_class.call(agent_run: run, requested_by: requester)

    expect(result.evidence).to have_attributes(status: "approved", integration_base_sha: "base-sha")
    expect(result.evidence).not_to eq(unavailable)
  end

  it "publishes unavailable evidence when the provider base changes during assessment" do
    changed = { head: "result-sha", base: "new-base" }
    allow(client).to receive(:pull_request_ref_oids).and_return({ head: "result-sha", base: "base-sha" }, changed)
    allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
      ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair", base_imported_paths: [], repair_authored_paths: []))

    result = described_class.call(agent_run: run, requested_by: requester)

    expect(result.evidence).to have_attributes(status: "unavailable", integration_base_sha: "new-base")
  end

  it "preserves a rejected semantic decision" do
    allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
      ConflictRepairs::AssessScope::Result.new(status: "rejected", explanation: "Gemfile is unrelated", base_imported_paths: [], repair_authored_paths: [ "Gemfile" ]))

    expect(described_class.call(agent_run: run, requested_by: requester).evidence).to have_attributes(status: "rejected", repair_authored_paths: [ "Gemfile" ])
  end

  it "refuses a non-failed producer without provider or harness I/O" do
    run.update!(status: "completed")
    expect(client).not_to receive(:pull_request_ref_oids)
    expect(ConflictRepairs::AssessScope).not_to receive(:call)

    expect(described_class.call(agent_run: run, requested_by: requester)).to have_attributes(status: :refused, reason: "producer_is_not_an_immutable_failed_repair")
  end

  context "when bookkeeping times out after a completed repair push" do
    let(:phase_origin) { 5.minutes.ago }

    before do
      run.update!(status: "timeout", completed_at: phase_origin + 120,
        error_message: "Stale run detected: completion did not finish",
        external_metadata: run.external_metadata.merge("conflict_repair_scope_assessment" => {
          "status" => "unavailable", "base_sha" => "pre-sha",
          "integration_base_sha" => "base-sha", "head_sha" => "result-sha"
        }))
      AgentRunPhase.record!(agent_run: run, phase_key: "run_agent", phase_group: "agent",
        started_at: phase_origin, finished_at: phase_origin + 60)
      AgentRunPhase.record!(agent_run: run, phase_key: "push_branch", phase_group: "post",
        started_at: phase_origin + 65, finished_at: phase_origin + 70)
      AgentRunPhase.record!(agent_run: run, phase_key: "complete_existing_pr_run", phase_group: "post",
        started_at: phase_origin + 75, finished_at: phase_origin + 100, status: "failed",
        metadata: { "scope_assessment_status" => "unavailable" })
    end

    it "records artifact-only evidence without changing the timed-out producer" do
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
        ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair", base_imported_paths: [], repair_authored_paths: []))
      original = run.attributes.slice("status", "error_message", "result_commit_sha", "runners_attempted", "external_metadata")

      result = nil
      expect { result = described_class.call(agent_run: run, requested_by: requester) }.not_to change(AgentRun, :count)

      expect(result).to be_accepted
      expect(result.evidence).to have_attributes(status: "approved", result_sha: "result-sha", pre_run_sha: "pre-sha")
      expect(run.reload.attributes.slice(*original.keys)).to eq(original)
    end

    it "retains an existing rejected decision without another assessment" do
      rejected = ConflictRepairScopeEvidence.create!(agent_run: run, account: project.account, project:, issue:, requested_by: requester,
        pre_run_sha: "pre-sha", integration_base_sha: "base-sha", result_sha: "result-sha", provider_head_sha: "result-sha",
        status: "rejected", explanation: "unrelated change", base_imported_paths: [], repair_authored_paths: [ "Gemfile" ])
      expect(ConflictRepairs::AssessScope).not_to receive(:call)

      expect(described_class.call(agent_run: run, requested_by: requester).evidence).to eq(rejected)
      expect(run.reload.status).to eq("timeout")
    end

    it "preserves an earlier timeout when the failed completion was recorded later" do
      timed_out_at = phase_origin + 90
      run.update!(completed_at: timed_out_at)
      timed_out_at = AgentRun.where(id: run.id).pick(:completed_at)
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
        ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair", base_imported_paths: [], repair_authored_paths: []))

      expect(described_class.call(agent_run: run, requested_by: requester)).to be_accepted
      expect(run.reload).to have_attributes(status: "timeout", completed_at: timed_out_at)
    end

    it "refuses a timeout without a completed push before external work" do
      run.agent_run_phases.find_by!(phase_key: "push_branch").destroy!
      expect(client).not_to receive(:pull_request_ref_oids)
      expect(ConflictRepairs::AssessScope).not_to receive(:call)

      expect(described_class.call(agent_run: run, requested_by: requester).status).to eq(:refused)
    end

    it "refuses a newer failed push instead of trusting an older completed phase" do
      AgentRunPhase.record!(agent_run: run, phase_key: "push_branch", phase_group: "post",
        started_at: phase_origin + 105, finished_at: phase_origin + 110, status: "failed")
      expect(client).not_to receive(:pull_request_ref_oids)
      expect(ConflictRepairs::AssessScope).not_to receive(:call)

      expect(described_class.call(agent_run: run, requested_by: requester).status).to eq(:refused)
    end

    it "refuses a push that predates the completed coding phase" do
      run.agent_run_phases.find_by!(phase_key: "push_branch").update!(started_at: phase_origin + 55)
      expect(client).not_to receive(:pull_request_ref_oids)
      expect(ConflictRepairs::AssessScope).not_to receive(:call)

      expect(described_class.call(agent_run: run, requested_by: requester).status).to eq(:refused)
    end

    it "refuses scope evidence bound to a different result" do
      metadata = run.external_metadata.deep_dup
      metadata.fetch("conflict_repair_scope_assessment")["head_sha"] = "other-result"
      run.update!(external_metadata: metadata)
      expect(client).not_to receive(:pull_request_ref_oids)
      expect(ConflictRepairs::AssessScope).not_to receive(:call)

      expect(described_class.call(agent_run: run, requested_by: requester).status).to eq(:refused)
    end
  end

  it "refuses a manual producer without provider or harness I/O" do
    run.update!(trigger_type: "manual")
    expect(client).not_to receive(:pull_request_ref_oids)
    expect(ConflictRepairs::AssessScope).not_to receive(:call)

    expect(described_class.call(agent_run: run, requested_by: requester)).to have_attributes(status: :refused, reason: "producer_is_not_an_immutable_failed_repair")
  end

  it "refuses a missing or removed requester before provider or semantic I/O" do
    expect(client).not_to receive(:pull_request_ref_oids)
    expect(ConflictRepairs::AssessScope).not_to receive(:call)

    expect(described_class.call(agent_run: run)).to have_attributes(status: :refused, reason: "requesting_actor_not_authorized")
  end

  it "does not reuse evidence when the integration base changes" do
    ConflictRepairScopeEvidence.create!(agent_run: run, account: project.account, project:, issue:, requested_by: requester,
      pre_run_sha: "pre-sha", integration_base_sha: "old-base", result_sha: "result-sha", provider_head_sha: "result-sha",
      status: "approved", explanation: "old base", base_imported_paths: [], repair_authored_paths: [])
    allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
      ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "new base", base_imported_paths: [], repair_authored_paths: []))

    result = described_class.call(agent_run: run, requested_by: requester)

    expect(result.evidence.integration_base_sha).to eq("base-sha")
  end

  it "refuses comparison work when the requester loses authorization during the head read" do
    allow(client).to receive(:pull_request_ref_oids) do
      requester.add_role(:viewer, project.account)
      expect(AgentRunPolicy.new(requester.reload, run).retry?).to be(false)
      { head: "result-sha", base: "base-sha" }
    end
    expect(client).not_to receive(:compare_summary)
    expect(ConflictRepairs::AssessScope).not_to receive(:call)

    expect(described_class.call(agent_run: run, requested_by: requester))
      .to have_attributes(status: :refused, reason: "requesting_actor_not_authorized", evidence: nil)
    expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
  end

  it "refuses further provider and semantic work after revocation during comparison" do
    expect(client).to receive(:compare_summary).once do
      requester.add_role(:viewer, project.account)
      expect(AgentRunPolicy.new(requester.reload, run).retry?).to be(false)
      { files: [] }
    end
    expect(ConflictRepairs::AssessScope).not_to receive(:call)

    expect(described_class.call(agent_run: run, requested_by: requester))
      .to have_attributes(status: :refused, reason: "requesting_actor_not_authorized", evidence: nil)
    expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
  end

  it "refuses publication when the requester loses authorization during semantic assessment" do
    allow(ConflictRepairs::AssessScope).to receive(:call) do
      requester.add_role(:viewer, project.account)
      expect(AgentRunPolicy.new(requester.reload, run).retry?).to be(false)
      ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair", base_imported_paths: [], repair_authored_paths: [])
    end

    expect(described_class.call(agent_run: run, requested_by: requester))
      .to have_attributes(status: :refused, reason: "requesting_actor_not_authorized", evidence: nil)
    expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
    expect(run.reload).to have_attributes(status: "failed", result_commit_sha: "result-sha")
  end

  it "refuses publication when the requester loses authorization during the final provider read" do
    allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
      ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair", base_imported_paths: [], repair_authored_paths: []))
    reads = 0
    allow(client).to receive(:pull_request_ref_oids) do
      reads += 1
      requester.add_role(:viewer, project.account) if reads == 2
      { head: "result-sha", base: "base-sha" }
    end

    expect(described_class.call(agent_run: run, requested_by: requester))
      .to have_attributes(status: :refused, reason: "requesting_actor_not_authorized", evidence: nil)
    expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
  end

  it "does not record an unavailable outcome for a requester revoked during failed provider work" do
    allow(client).to receive(:pull_request_ref_oids) do
      requester.add_role(:viewer, project.account)
      raise GithubClient::Error, "provider unavailable"
    end

    expect(described_class.call(agent_run: run, requested_by: requester))
      .to have_attributes(status: :refused, reason: "requesting_actor_not_authorized", evidence: nil)
    expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
  end
end
