# frozen_string_literal: true

require "spec_helper"
require "active_support/all"
require "zip"
require_relative "../../../app/services/github_client"
require_relative "../../../app/services/closeout_verifications/hosted_ci_artifact"
require_relative "../../../app/services/closeout_verifications/hosted_ci_contract"
require_relative "../../../scripts/lib/rspec_impact/results"
require_relative "../../../app/services/closeout_verifications/collect_hosted_ci"

RSpec.describe CloseoutVerifications::CollectHostedCi, :no_db do
  let(:client) { instance_double(GithubClient) }
  let(:context) do
    { "event_name" => "pull_request", "candidate_sha" => candidate, "pr_head_sha" => head,
      "base_sha" => base, "policy_sha" => base, "base_ref" => "main", "pr_number" => "9", "run_id" => "51", "attempt" => "2" }
  end
  let(:plan) { { "execution_scope" => "full", "context" => context, "spec_files" => inventory.keys.sort } }
  let(:run) do
    resource(id: 51, run_attempt: 2, workflow_id: 123, path: ".github/workflows/ci.yml", event: "pull_request",
      head_sha: head, status: "completed", conclusion: "success", repository: { id: 17, full_name: "owner/repo" })
  end
  let(:commit) { resource(sha: candidate, parents: [ { sha: base }, { sha: head } ], commit: { tree: { sha: "d" * 40 } }) }
  let(:tree) do
    resource(sha: "d" * 40, truncated: false,
      tree: inventory.map { |path, size| { path: path, size: size, sha: "e" * 40, type: "blob", mode: "100644" } })
  end
  let(:jobs) do
    5.times.map do |index|
      { id: 10 + index, run_id: 51, head_sha: head, name: "test-shard (#{index})", status: "completed", conclusion: "success",
        steps: [ { name: "Run tests", status: "completed", conclusion: "success" } ] }
    end + [ { id: 20, run_id: 51, head_sha: head, name: "test", status: "completed", conclusion: "success",
      steps: [ { name: "Verify test execution", status: "completed", conclusion: "success" } ] } ]
  end
  let(:entries) do
    result = { "rspec-impact-plan" => { "rspec-impact-plan.json" => JSON.generate(plan) } }
    partitions.each_with_index do |files, index|
      rows = files.map { |path| { "id" => "./#{path}[1:1]", "file_path" => "./#{path}", "status" => "passed" } }
      report = JSON.generate("examples" => rows, "summary" => { "example_count" => rows.size, "failure_count" => 0,
        "pending_count" => 0, "errors_outside_of_examples_count" => 0 })
      receipt = { "format_version" => 1, "index" => index, "count" => 5, "context" => context, "scope" => "full",
        "spec_files" => files, "executed_spec_files" => files, "pid" => 100 + index, "status" => "reported",
        "plan_sha256" => Digest::SHA256.hexdigest(JSON.generate(plan)), "report_sha256" => Digest::SHA256.hexdigest(report) }
      result["rspec-shard-#{index}"] = { "tmp/rspec-impact-execution-#{index}.json" => JSON.generate(receipt),
        "tmp/rspec-shard-#{index}.json" => report }
    end
    result
  end
  let(:archives) { entries.each_with_index.to_h { |(_name, files), index| [ 100 + index, zip(files) ] } }
  let(:artifacts) do
    entries.keys.each_with_index.map do |name, index|
      bytes = archives.fetch(100 + index)
      { id: 100 + index, name: name, size_in_bytes: bytes.bytesize, digest: "sha256:#{Digest::SHA256.hexdigest(bytes)}", expired: false,
        workflow_run: { id: 51, head_sha: head, repository_id: 17 } }
    end
  end

  before do
    allow(client).to receive_messages(actions_run: run, workflow_attempt_jobs: jobs, workflow_run_artifacts: artifacts,
      commit: commit, tree: tree, hosted_ci_implementation_sha256: GithubClient::IMPLEMENTATION_SHA256,
      workflow_definition: { workflow_id: 123, path: ".github/workflows/ci.yml", definition_sha: "f" * 40, source_sha: head })
    allow(client).to receive(:workflow_artifact_archive) { |_repo, artifact_id:, deadline:| archives.fetch(artifact_id) }
  end

  def head = "c" * 40
  def candidate = "a" * 40
  def base = "b" * 40
  def inventory = ("a".."f").each_with_index.to_h { |name, index| [ "spec/#{name}_spec.rb", 60 - index * 10 ] }
  def partitions = Paid::RspecShards.partition_inventory(inventory: inventory, count: 5)
  def target
    CloseoutVerifications::HostedCiContract.build(repository: "owner/repo", workflow_path: ".github/workflows/ci.yml",
      workflow_id: 123, definition_sha: "f" * 40, implementation_digest: CloseoutVerifications::HostedCiContract.implementation_digest)
  end

  def resource(**attributes)
    Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.com"), attributes)
  end

  def zip(files)
    Zip::OutputStream.write_buffer do |stream|
      files.each do |name, bytes|
        stream.put_next_entry(name)
        stream.write(bytes)
      end
    end.string
  end

  def replace_artifact(name)
    yield entries.fetch(name)
    artifact = artifacts.find { |record| record.fetch(:name) == name }
    bytes = zip(entries.fetch(name))
    archives[artifact.fetch(:id)] = bytes
    artifact.merge!(size_in_bytes: bytes.bytesize, digest: "sha256:#{Digest::SHA256.hexdigest(bytes)}")
  end

  def replace_context(values)
    revised = context.merge(values)
    replace_artifact("rspec-impact-plan") { |files| files["rspec-impact-plan.json"] = JSON.generate(plan.merge("context" => revised)) }
    digest = Digest::SHA256.hexdigest(entries.fetch("rspec-impact-plan").fetch("rspec-impact-plan.json"))
    5.times do |index|
      replace_artifact("rspec-shard-#{index}") do |files|
        path = "tmp/rspec-impact-execution-#{index}.json"
        receipt = JSON.parse(files.fetch(path)).merge("context" => revised, "plan_sha256" => digest)
        files[path] = JSON.generate(receipt)
      end
    end
  end

  def replace_report(index)
    replace_artifact("rspec-shard-#{index}") do |files|
      path = "tmp/rspec-shard-#{index}.json"
      report = JSON.parse(files.fetch(path))
      yield report
      files[path] = JSON.generate(report)
      receipt_path = "tmp/rspec-impact-execution-#{index}.json"
      receipt = JSON.parse(files.fetch(receipt_path)).merge("report_sha256" => Digest::SHA256.hexdigest(files.fetch(path)))
      files[receipt_path] = JSON.generate(receipt)
    end
  end

  def collect
    described_class.call(client: client, repository: "owner/repo", target: target, run_id: 51, attempt: 2,
      expected_head_sha: head, source_pr_number: 9, deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5)
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "looks up the candidate tree by its tree object identity rather than a commit alias" do
    alias_tree = resource(sha: candidate, truncated: false, tree: tree.tree)
    allow(client).to receive(:tree).with("owner/repo", candidate, recursive: true).and_return(alias_tree)
    allow(client).to receive(:tree).with("owner/repo", "d" * 40, recursive: true).and_return(tree)

    expect(collect.outcome).to eq("passed")
    expect(client).to have_received(:tree).with("owner/repo", "d" * 40, recursive: true)
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-005
  it "verifies all shards, inventory, receipts and reports before claiming complete RSpec execution" do
    result = collect

    expect(result.outcome).to eq("passed")
    expect(result.evidence).to include("kind" => "hosted_ci", "environment" => "github_actions",
      "provider_outcome" => "success", "coverage_outcome" => "complete")
    expect(result.evidence.fetch("summary")).to include("example_count" => 6, "pending_count" => 0,
      "full_rspec_execution_complete" => true)
    expect(result.evidence.fetch("artifacts").size).to eq(6)
  end

  # @spec HOSTED-CI-EVIDENCE-003
  it "rejects an authenticated run for a different repository" do
    run.repository[:full_name] = "other/repo"

    expect(collect.outcome).to eq("wrong_identity")
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-006
  it "keeps a changed run attempt distinct from current evidence" do
    run[:run_attempt] = 3

    expect(collect.outcome).to eq("stale")
  end

  # @spec HOSTED-CI-EVIDENCE-005 HOSTED-CI-EVIDENCE-006
  it "does not mistake an unfinished workflow for executed success" do
    run[:status] = "in_progress"
    run[:conclusion] = nil
    expect(client).not_to receive(:workflow_artifact_archive)

    expect(collect.outcome).to eq("waiting")
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "rejects a skipped test step even when jobs and aggregate are green" do
    jobs.first.fetch(:steps).first[:conclusion] = "skipped"

    expect(collect.outcome).to eq("partial")
  end

  # @spec HOSTED-CI-EVIDENCE-005 HOSTED-CI-EVIDENCE-006
  it "preserves workflow failure independently of complete passing test coverage" do
    run[:conclusion] = "failure"

    result = collect
    expect(result.outcome).to eq("failed")
    expect(result.evidence).to include("provider_outcome" => "failure", "coverage_outcome" => "complete")
  end

  # @spec HOSTED-CI-EVIDENCE-006
  it "retains cancellation and job failure evidence" do
    run[:conclusion] = "cancelled"
    jobs.first[:conclusion] = "cancelled"

    result = collect
    expect(result.outcome).to eq("cancelled")
    expect(result.evidence.fetch("jobs").first).to include("id" => 10, "conclusion" => "cancelled")
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-005
  it "refuses an incomplete artifact set" do
    artifacts.reject! { |record| record[:name] == "rspec-shard-4" }

    expect(collect.outcome).to eq("missing")
  end

  # @spec HOSTED-CI-EVIDENCE-003
  it "rejects an artifact attached to another run before downloading it" do
    artifacts.first.fetch(:workflow_run)[:id] = 99
    expect(client).not_to receive(:workflow_artifact_archive)

    expect(collect.outcome).to eq("wrong_identity")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "requires provider SHA256 digests and refuses expired artifacts" do
    artifacts.first[:expired] = true

    expect(collect.outcome).to eq("unavailable")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "does not trust changed archive bytes even when the provider job is green" do
    archives[100] = archives.fetch(100) + "changed"

    expect(collect.outcome).to eq("unavailable")
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "rejects a plan that omits a provider-backed candidate spec" do
    replace_artifact("rspec-impact-plan") do |files|
      record = JSON.parse(files.fetch("rspec-impact-plan.json"))
      record.fetch("spec_files").pop
      files["rspec-impact-plan.json"] = JSON.generate(record)
    end

    expect(collect.outcome).to eq("partial")
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "rejects candidate parents that do not bind the CI base and PR head" do
    commit[:parents] = [ { sha: head }, { sha: base } ]

    expect(collect.outcome).to eq("wrong_identity")
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-006
  it "rejects report receipts retained from an older attempt despite valid archive hashes" do
    replace_artifact("rspec-shard-0") do |files|
      record = JSON.parse(files.fetch("tmp/rspec-impact-execution-0.json"))
      record["context"] = record.fetch("context").merge("attempt" => "1")
      files["tmp/rspec-impact-execution-0.json"] = JSON.generate(record)
    end

    expect(collect.outcome).to eq("stale")
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-006
  it "keeps an older plan attempt distinct from current provider identity" do
    replace_context("attempt" => "1")

    expect(collect.outcome).to eq("stale")
  end

  # @spec HOSTED-CI-EVIDENCE-004 HOSTED-CI-EVIDENCE-005
  it "rejects duplicate required artifact names rather than describing them as missing" do
    artifacts << artifacts.first.merge(id: 999)

    expect(collect.outcome).to eq("partial")
  end

  # @spec HOSTED-CI-EVIDENCE-004 HOSTED-CI-EVIDENCE-006
  it "keeps a missing report entry distinct from unavailable transport" do
    replace_artifact("rspec-shard-0") { |files| files.delete("tmp/rspec-shard-0.json") }

    expect(collect.outcome).to eq("missing")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "does not persist unapproved context fields from otherwise coherent artifacts" do
    replace_context("artifact_url" => "https://example.invalid/?sig=private-marker")

    result = collect
    expect(result.outcome).to eq("wrong_identity")
    expect(JSON.generate(result.evidence)).not_to include("private-marker")
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-004
  it "binds the base reference instead of retaining arbitrary context text" do
    replace_context("base_ref" => "https://example.invalid/?sig=private-marker")

    result = collect
    expect(result.outcome).to eq("wrong_identity")
    expect(JSON.generate(result.evidence)).not_to include("private-marker")
  end

  # @spec HOSTED-CI-EVIDENCE-004 HOSTED-CI-EVIDENCE-005
  it "normalizes an unsupported candidate path to a partial observation" do
    path = "spec/bad\\name_spec.rb"
    tree.tree.first[:path] = path
    replace_artifact("rspec-impact-plan") do |files|
      record = JSON.parse(files.fetch("rspec-impact-plan.json"))
      record["spec_files"] = (record.fetch("spec_files") - [ "spec/a_spec.rb" ] + [ path ]).sort
      files["rspec-impact-plan.json"] = JSON.generate(record)
    end

    result = collect
    expect(result.outcome).to eq("partial")
    expect(result.reason).to eq("candidate_inventory_invalid")
  end

  # @spec HOSTED-CI-EVIDENCE-006
  it "retains verified failed report identities without turning them into successful execution" do
    run[:conclusion] = "failure"
    jobs.first[:conclusion] = "failure"
    replace_report(0) do |report|
      report.fetch("examples").first["status"] = "failed"
      report.fetch("summary")["failure_count"] = 1
    end

    result = collect
    expect(result.outcome).to eq("failed")
    expect(result.evidence.fetch("report_observations")).to include("failed_example_count" => 1,
      "failed_example_ids" => [ "./spec/a_spec.rb[1:1]" ], "full_rspec_execution_complete" => false)
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-007
  it "rechecks the provider attempt after reading a complete artifact set" do
    changed = resource(**run.to_h.merge(run_attempt: 3))
    allow(client).to receive(:actions_run).and_return(run, changed)

    result = collect
    expect(result.outcome).to eq("stale")
    expect(result.evidence.fetch("coverage_outcome")).to eq("unverified")
    expect(result.evidence.fetch("summary")).to eq({})
    expect(result.evidence.fetch("historical_summary")).not_to be_empty
  end

  # @spec HOSTED-CI-EVIDENCE-007
  it "rechecks provider identity even when artifact coverage is missing" do
    changed = resource(**run.to_h.merge(run_attempt: 3))
    allow(client).to receive(:actions_run).and_return(run, changed)
    artifacts.reject! { |record| record[:name] == "rspec-shard-4" }

    expect(collect.outcome).to eq("stale")
  end

  # @spec HOSTED-CI-EVIDENCE-006 HOSTED-CI-EVIDENCE-007
  it "does not turn a newly pending provider state into a failed verification" do
    pending = resource(**run.to_h.merge(status: "in_progress", conclusion: nil))
    allow(client).to receive(:actions_run).and_return(run, pending)

    result = collect
    expect(result.outcome).to eq("waiting")
    expect(result.evidence.fetch("coverage_outcome")).to eq("unverified")
    expect(result.evidence.fetch("summary")).to eq({})
  end

  # @spec HOSTED-CI-EVIDENCE-006 HOSTED-CI-EVIDENCE-007
  it "keeps prior coverage historical when final provider authentication is unavailable" do
    reads = 0
    allow(client).to receive(:actions_run) do
      reads += 1
      raise GithubClient::AuthenticationError if reads > 1

      run
    end

    result = collect
    expect(result.outcome).to eq("unavailable")
    expect(result.evidence.fetch("coverage_outcome")).to eq("unverified")
    expect(result.evidence.fetch("summary")).to eq({})
    expect(result.evidence.fetch("historical_summary")).not_to be_empty
  end

  # @spec HOSTED-CI-EVIDENCE-004 HOSTED-CI-EVIDENCE-006
  it "does not start another provider read after collection times out" do
    expect(client).to receive(:actions_run).once.and_return(run)
    allow(client).to receive(:workflow_artifact_archive).and_raise(Timeout::Error)

    expect(collect.outcome).to eq("unavailable")
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-004
  it "does not retain arbitrary structured provider conclusions as outcome evidence" do
    run[:conclusion] = { archive_download_url: "https://example.test/private-grant" }

    result = collect
    expect(result.outcome).to eq("unavailable")
    expect(JSON.generate(result.evidence)).not_to include("private-grant")
  end

  # @spec HOSTED-CI-EVIDENCE-004 HOSTED-CI-EVIDENCE-006
  it "names a rejected artifact redirect instead of reporting a provider outage" do
    allow(client).to receive(:workflow_artifact_archive)
      .and_raise(GithubClient::RedirectNotApprovedError.new("Actions artifact redirect target is not approved", resource: :artifact))

    result = collect
    expect(result.outcome).to eq("unavailable")
    expect(result.reason).to eq("artifact_redirect_not_approved")
    expect(result.evidence.fetch("collection_reason")).to eq("artifact_redirect_not_approved")
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-004
  it "bounds provider job names before retaining them" do
    jobs.first[:name] = "x" * 1_000

    result = collect
    expect(result.outcome).to eq("unavailable")
    expect(result.evidence.fetch("jobs")).to eq([])
  end

  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-004
  it "rejects structured job conclusions before they can enter the evidence record" do
    jobs.first[:conclusion] = { archive_download_url: "https://example.test/private-grant" }

    result = collect
    expect(result.outcome).to eq("unavailable")
    expect(JSON.generate(result.evidence)).not_to include("private-grant")
  end
end
