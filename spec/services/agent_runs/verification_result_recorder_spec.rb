# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRuns::VerificationResultRecorder do
  # @spec LIVE-PREVIEW-005 PROJECT-READINESS-011 PROJECT-READINESS-012
  let(:project) { create(:project, screenshot_settings: { "verification_enabled" => true }) }
  let(:issue) { create(:issue, project: project) }
  let(:agent_run) { create(:agent_run, project: project, issue: issue) }
  let(:repo_path) { Dir.mktmpdir("verification-result-spec") }
  let(:result_path) { File.join(repo_path, AgentRuns::VerificationPrompt::RESULT_PATH) }
  let(:log_path) { File.join(repo_path, AgentRuns::VerificationPrompt::APP_LOG_PATH) }
  let(:report_artifact_payload) do
    {
      lane: "object_storage",
      kind: "generated_report",
      content_type: "application/pdf",
      storage_key: "reports/acme/widgets/pr-42/report.pdf",
      url: "https://artifacts.test/report.pdf",
      context: {
        account_id: project.account_id,
        project_id: project.id,
        agent_run_id: agent_run.id
      },
      metadata: {
        filename: "report.pdf",
        note: "Generated summary report"
      }
    }
  end
  let(:normalized_report_artifact) do
    {
      "lane" => "object_storage",
      "kind" => "generated_report",
      "content_type" => "application/pdf",
      "storage_key" => "reports/acme/widgets/pr-42/report.pdf",
      "url" => "https://artifacts.test/report.pdf",
      "context" => {
        "account_id" => project.account_id,
        "project_id" => project.id,
        "agent_run_id" => agent_run.id
      },
      "metadata" => {
        "filename" => "report.pdf",
        "note" => "Generated summary report"
      }
    }
  end
  let(:criterion_report) do
    [
      {
        id: "AC-1", status: "passed", assertions: [ "Settings were saved" ],
        verification: {
          kind: "permanent_system_test",
          references: [ { locator: "spec/system/settings_spec.rb:42", result: "passed" } ]
        }
      },
      {
        id: "AC-2", status: "skipped",
        verification: {
          kind: "ephemeral_system_test",
          references: [ { locator: ".ephemeral-tests/settings_spec.rb:18", result: "skipped", reason: "ephemeral_job_skipped" } ]
        }
      },
      { id: "AC-3", status: "not_run", verification: { kind: "browser_flow" } },
      {
        id: "AC-4", status: "failed",
        verification: {
          kind: "unit_or_service_test",
          references: [ { locator: "spec/services/models_spec.rb:27", result: "failed" } ]
        }
      }
    ]
  end

  before do
    allow(ArtifactStorage).to receive(:configured?).and_return(false)
    FileUtils.mkdir_p(File.dirname(result_path))
  end

  after do
    FileUtils.rm_rf(repo_path)
  end

  context "with a container workspace" do # @spec LIVE-PREVIEW-010 LIVE-PREVIEW-013
    let(:environment) { instance_double(Containers::Provision) }

    before do
      FileUtils.mkdir_p(File.join(remote_path, "tmp"))
      allow(environment).to receive(:execute) do |command, **_options|
        mapped = command.dup
        mapped[4] = remote_path
        stdout, stderr, status = Open3.capture3(*mapped)
        Containers::Provision::Result.new(success: status.success?, data: { stdout: stdout, stderr: stderr, exit_code: status.exitstatus })
      end
    end

    after { FileUtils.remove_entry(remote_path) }

    def remote_path
      File.join(repo_path, "container-workspace")
    end

    def record_remote
      described_class.call(agent_run: agent_run, repo_path: repo_path, execution_environment: environment)
    end

    def remote_receipt(content)
      File.write(File.join(remote_path, AgentRuns::VerificationPrompt::RESULT_PATH), content)
    end

    def commit_remote_input
      File.write(File.join(remote_path, "sample.txt"), "container input\n")
      [ [ "init", "--quiet" ], [ "add", "sample.txt" ],
        [ "-c", "user.email=test@example.test", "-c", "user.name=Test", "commit", "--quiet", "-m", "Fixture" ] ].each do |arguments|
        _output, error, status = Open3.capture3("git", "-C", remote_path, *arguments)
        raise error unless status.success?
      end
      Open3.capture3("git", "-C", remote_path, "rev-parse", "HEAD").first.strip
    end

    it "persists and cleans up the container receipt without reading or removing a host receipt" do
      File.write(result_path, '{"status":"passed","summary":"Host decoy"}')
      remote_receipt('{"status":"skipped","summary":"Browser unavailable"}')
      File.write(File.join(remote_path, AgentRuns::VerificationPrompt::APP_LOG_PATH), "remote boot\n")

      result = record_remote

      expect(result).to include("status" => "skipped", "summary" => "Browser unavailable", "app_log_tail" => "remote boot\n")
      expect(agent_run.reload.verification_result).to include("status" => "skipped")
      expect(File).to exist(result_path)
      expect(File).not_to exist(File.join(remote_path, AgentRuns::VerificationPrompt::RESULT_PATH))
      expect(result.dig("evidence", "runtime_configuration")).to include("state" => "unavailable")
    end

    it "reports unavailable transport rather than using a same-named host receipt" do
      File.write(result_path, '{"status":"passed"}')
      remote_receipt('{"status":"skipped"}')
      allow(environment).to receive(:execute).and_raise(IOError, "connection unavailable")

      expect(record_remote).to include("status" => "not_run", "reason" => "verification_result_unavailable")
      expect(File).to exist(File.join(remote_path, AgentRuns::VerificationPrompt::RESULT_PATH))
    end

    it "keeps the receipt available for retry when persistence fails" do
      remote_receipt('{"status":"skipped"}')
      allow(agent_run).to receive(:update!).and_raise(ActiveRecord::RecordNotSaved, "write failed")

      expect { record_remote }.to raise_error(ActiveRecord::RecordNotSaved)
      expect(File).to exist(File.join(remote_path, AgentRuns::VerificationPrompt::RESULT_PATH))
    end

    it "cleans transient logs and PID files when there is no result to persist" do
      transient_paths = AgentRuns::VerificationPrompt::TRANSIENT_PATHS - [ AgentRuns::VerificationPrompt::RESULT_PATH ]
      transient_paths.each { |path| File.write(File.join(remote_path, path), "temporary data") }

      result = described_class.call(agent_run: agent_run, repo_path: repo_path,
        execution_environment: environment, record_missing: false)

      expect(result).to be_nil
      transient_paths.each { |path| expect(File).not_to exist(File.join(remote_path, path)) }
      expect(agent_run.reload.verification_result).to eq({})
    end

    it "cleans transient files when a failed persistence has no receipt to preserve" do
      transient_paths = AgentRuns::VerificationPrompt::TRANSIENT_PATHS - [ AgentRuns::VerificationPrompt::RESULT_PATH ]
      transient_paths.each { |path| File.write(File.join(remote_path, path), "temporary data") }
      allow(agent_run).to receive(:update!).and_raise(ActiveRecord::RecordNotSaved, "write failed")

      expect {
        described_class.call(agent_run: agent_run, repo_path: repo_path, execution_environment: environment,
          fallback_result: { "status" => "skipped" }, record_missing: false)
      }.to raise_error(ActiveRecord::RecordNotSaved)
      transient_paths.each { |path| expect(File).not_to exist(File.join(remote_path, path)) }
    end

    it "rejects malformed, oversized and symlinked receipts" do
      remote_receipt('{"status":')
      expect(record_remote).to include("status" => "failed", "reason" => "invalid_verification_result_json")

      remote_receipt("x" * (AgentRuns::VerificationWorkspace::MAX_BYTES + 1))
      expect(record_remote).to include("status" => "failed", "reason" => "verification_result_too_large")

      File.symlink(result_path, File.join(remote_path, AgentRuns::VerificationPrompt::RESULT_PATH))
      expect(record_remote).to include("status" => "failed", "reason" => "verification_result_inaccessible")
    end

    it "binds repository input validation to the container's commit and content" do
      revision = commit_remote_input
      payload = JSON.generate(status: "passed", acceptance_criteria: [
        { id: "AC-remote", status: "passed", verification: {
          kind: "unit_or_service_test", rationale: "Inspected the committed input.", inputs: [
            { type: "repository_file", path: "sample.txt", revision: revision, digest: Digest::SHA256.hexdigest("container input\n") }
          ]
        } }
      ])
      remote_receipt(payload)

      result = record_remote

      expect(result.dig("evidence", "tested_commit")).to eq(revision)
      expect(result.dig("evidence", "coverage").first["state"]).to eq("unverified")
      receipt = result.dig("evidence", "coverage").first["input_receipt"]
      expect(receipt).to include("state" => "verified", "references" => [ hash_including("state" => "verified", "revision" => revision) ])

      remote_receipt(payload)
      allow(environment).to receive(:execute).with(array_including("digest"), timeout: 15, stream: false)
        .and_return(Containers::Provision::Result.failure(error: "transport unavailable"))

      unavailable = record_remote.dig("evidence", "coverage").first.fetch("input_receipt")
      expect(unavailable).to include("state" => "unavailable")
      expect(unavailable.fetch("references").first).to include("verdict_reason" => "repository_input_not_observed")
    end

    it "rejects a receipt explicitly naming a different run" do
      remote_receipt(JSON.generate(agent_run_id: agent_run.id + 1, status: "passed"))

      expect(record_remote).to include("status" => "failed", "reason" => "verification_result_run_mismatch")
    end

    it "contradicts a container receipt citing a path absent at the reviewed revision" do
      revision = commit_remote_input
      remote_receipt(JSON.generate(status: "passed", acceptance_criteria: [
        { id: "AC-remote", status: "passed", verification: {
          kind: "unit_or_service_test", rationale: "Inspected the cited input.", inputs: [
            { type: "repository_file", path: "missing.txt", revision: revision, digest: "0" * 64 }
          ]
        } }
      ]))

      receipt = record_remote.dig("evidence", "coverage").first.fetch("input_receipt")

      expect(receipt).to include("state" => "contradicted")
      expect(receipt.fetch("references").first).to include("verdict_reason" => "path_missing_or_inaccessible")
    end

    it "retains receipt identity on post-push fallback without binding a new legacy receipt" do
      remote_receipt(JSON.generate(agent_run_id: agent_run.id, status: "skipped"))
      first = record_remote
      rebound = described_class.call(agent_run: agent_run, repo_path: repo_path,
        execution_environment: environment, fallback_result: first, record_missing: false)

      expect(rebound.dig("evidence", "receipt_run_id")).to eq(agent_run.id)
      expect(rebound.dig("evidence", "limitations")).not_to include("verification_receipt_run_identity_unavailable")

      remote_receipt('{"status":"skipped"}')
      expect(record_remote.dig("evidence", "limitations")).to include("verification_receipt_run_identity_unavailable")
    end

    it "preserves retained artifact evidence when post-push workspace transport is unavailable" do
      revision = commit_remote_input
      storage = instance_double(ArtifactStorage, upload_io: "https://artifacts.test/verification.log")
      allow(ArtifactStorage).to receive_messages(configured?: true, new: storage)
      remote_receipt(JSON.generate(artifact_receipt_payload(path: AgentRuns::VerificationPrompt::APP_LOG_PATH)))
      File.write(File.join(remote_path, AgentRuns::VerificationPrompt::APP_LOG_PATH), "request completed\n")
      first = record_remote
      retained = first.dig("evidence", "observed_artifacts").sole
      allow(environment).to receive(:execute).and_raise(IOError, "connection unavailable")

      rebound = described_class.call(agent_run: agent_run, repo_path: repo_path,
        execution_environment: environment, fallback_result: first, record_missing: false,
        result_commit: "b" * 40)

      expect(retained).to include("state" => "retained", "tested_commit" => revision, "storage_key" => be_present)
      expect(rebound.dig("evidence", "observed_artifacts")).to eq([ retained ])
      expect(input_receipt_for(rebound)).to include("state" => "stale")
    end

    it "does not attribute an unrelated fallback to an earlier bound receipt" do
      remote_receipt(JSON.generate(agent_run_id: agent_run.id, status: "skipped"))
      record_remote

      result = described_class.call(agent_run: agent_run, repo_path: repo_path, execution_environment: environment,
        fallback_result: { "status" => "skipped", "summary" => "Different setup failure" }, record_missing: false)

      expect(result.dig("evidence", "receipt_run_id")).to be_nil
      expect(result.dig("evidence", "limitations")).to include("verification_receipt_run_identity_unavailable")
    end

    it "bounds and redacts report prose before persistence" do
      secret = "AKIAIOSFODNN7EXAMPLE"
      remote_receipt(JSON.generate(agent_run_id: agent_run.id, status: "passed",
        summary: "#{secret} " + "x" * 3000, details: secret,
        browser_steps: [ secret ], start_command: "echo #{secret}"))

      result = record_remote

      expect(result.to_json).not_to include(secret)
      expect(result.fetch("summary").bytesize).to be <= described_class::MAX_INPUT_EXCERPT_BYTES
      expect(agent_run.reload.verification_result.to_json).not_to include(secret)
    end

    it "does not claim current freshness when the container revision cannot be observed" do
      agent_run.update!(result_commit_sha: "a" * 40)
      remote_receipt('{"status":"skipped"}')

      expect(record_remote.dig("evidence", "freshness")).to include("state" => "unbound", "reason" => "workspace_revision_unavailable")
    end
  end

  def expect_criterion_coverage(result)
    expect(result.dig("evidence", "coverage")).to include(
      hash_including(
        "id" => "AC-1", "reported_status" => "passed", "state" => "unverified",
        "reported_verification" => hash_including("kind" => "permanent_system_test")
      ),
      hash_including("id" => "AC-2", "reported_status" => "skipped", "state" => "skipped", "reason" => "reported_skipped"),
      hash_including("id" => "AC-3", "reported_status" => "not_run", "state" => "not_run"),
      hash_including("id" => "AC-4", "reported_status" => "failed", "state" => "contradicted", "reason" => "reported_failure")
    )
  end

  def write_verification_result(payload)
    File.write(result_path, JSON.generate(payload))
  end

  def input_receipt_for(result)
    result.dig("evidence", "coverage").sole.fetch("input_receipt")
  end

  def expect_verified_repository_receipt(result)
    coverage = result.dig("evidence", "coverage").sole
    expect(coverage).to include("state" => "unverified")
    expect(coverage.fetch("reported_verification")).to include(
      "rationale" => "Exercises settings persistence.",
      "limitations" => [ "Does not prove all settings variants." ]
    )
    expect(coverage.dig("input_receipt", "state")).to eq("verified")
    expect(coverage.dig("input_receipt", "references", 0)).to include("state" => "verified", "path" => "spec/system/settings_spec.rb")
  end

  def expect_redacted_criterion_text(result)
    coverage = result.dig("evidence", "coverage").sole
    expect(coverage.dig("reported_verification", "rationale")).to eq("Contains token [REDACTED:aws_key] inline")
    expect(coverage.dig("reported_verification", "limitations").first).to eq("Contains token [REDACTED:aws_key] inline")
    expect(coverage.dig("reported_verification", "limitations").last.bytesize).to be <= described_class::MAX_INPUT_EXCERPT_BYTES
    expect(coverage.dig("reported_verification", "inputs", 0, "excerpt")).to eq("Contains token [REDACTED:aws_key] inline")
    expect(coverage.fetch("reported_assertions")).to eq([ "Contains token [REDACTED:aws_key] inline" ])
    expect(coverage.fetch("reported_steps")).to eq([ "Contains token [REDACTED:aws_key] inline" ])
    reported_criterion = result.fetch("reported_acceptance_criteria").sole
    expect(reported_criterion.fetch("assertions")).to eq([ "Contains token [REDACTED:aws_key] inline" ])
    expect(reported_criterion.fetch("steps")).to eq([ "Contains token [REDACTED:aws_key] inline" ])
  end

  def add_secret_bearing_criterion_text(payload, secret)
    text = "Contains token #{secret} inline"
    criterion = payload.fetch(:acceptance_criteria).sole
    criterion[:assertions] = [ text ]
    criterion[:steps] = [ text ]
    verification = criterion.fetch(:verification)
    verification.merge!(kind: text, reason: text, rationale: text, limitations: [ text, "x" * 3_000 ])
    verification[:references] = [ { locator: "spec/system/settings_spec.rb:42", result: text, reason: text } ]
    verification[:inputs] = [ {
      type: "repository_file", path: "spec/system/settings_spec.rb", revision: "a" * 40, digest: "0" * 64,
      excerpt: text, result: text
    } ]
  end

  def repository_input_criteria(count)
    count.times.each_slice(described_class::MAX_CRITERION_INPUTS).with_index.map do |indexes, criterion_index|
      inputs = indexes.map do |index|
        { type: "repository_file", path: "spec/system/settings_#{index}.rb", revision: "a" * 40, digest: "0" * 64 }
      end
      {
        id: "AC-#{criterion_index}", status: "passed",
        verification: { kind: "unit_or_service_test", rationale: "Inspect inputs.", inputs: inputs }
      }
    end
  end

  def repository_receipt_payload(digest)
    {
      status: "passed",
      acceptance_criteria: [ {
        id: "AC-1", status: "passed",
        verification: {
          kind: "permanent_system_test", rationale: "Exercises settings persistence.",
          limitations: [ "Does not prove all settings variants." ],
          inputs: [ { type: "repository_file", path: "spec/system/settings_spec.rb", revision: "a" * 40, digest: } ]
        }
      } ]
    }
  end

  def artifact_receipt_payload(identity)
    {
      status: "passed",
      acceptance_criteria: [ {
        id: "AC-1", status: "passed",
        verification: {
          kind: "unit_or_service_test", rationale: "The retained log records the exercised request.",
          inputs: [ { type: "artifact", **identity } ]
        }
      } ]
    }
  end

  def retain_app_log(payload)
    storage = instance_double(ArtifactStorage, upload_io: "https://artifacts.test/verification.log")
    allow(ArtifactStorage).to receive_messages(configured?: true, new: storage)
    write_verification_result(payload)
    File.write(log_path, "request completed\n")
  end

  def write_repository_file(relative_path, content)
    path = File.join(repo_path, relative_path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def commit_repository_file(relative_path)
    system("git", "-C", repo_path, "init", "--quiet", exception: true)
    system("git", "-C", repo_path, "config", "user.email", "verification@example.test", exception: true)
    system("git", "-C", repo_path, "config", "user.name", "Verification Spec", exception: true)
    system("git", "-C", repo_path, "add", relative_path, exception: true)
    system("git", "-C", repo_path, "commit", "--quiet", "-m", "test fixture", exception: true)
    revision, status = Open3.capture2("git", "-C", repo_path, "rev-parse", "HEAD")
    raise "fixture commit unavailable" unless status.success?

    revision.strip
  end

  it "persists the recorded verification result and app log tail onto the run" do
    File.write(result_path, JSON.generate(
      status: "passed",
      summary: "Verified the updated settings form.",
      app_url: "http://localhost:3000/settings",
      used_browser_tools: true,
      browser_steps: [ "Opened settings", "Saved the form" ],
      artifacts: [ { kind: "app_log", path: AgentRuns::VerificationPrompt::APP_LOG_PATH } ]
    ))
    File.write(log_path, "line 1\nline 2\n")

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    expect(agent_run.reload.verification_result).to include(
      "status" => "passed",
      "summary" => "Verified the updated settings form.",
      "app_url" => "http://localhost:3000/settings",
      "used_browser_tools" => true,
      "browser_steps" => [ "Opened settings", "Saved the form" ],
      "app_log_tail" => "line 1\nline 2\n", "app_log_truncated" => false
    )
    expect(File).not_to exist(result_path)
    expect(File).not_to exist(log_path)
  end

  it "removes transient files when the run records no evidence" do
    review_run = create(:agent_run, :existing_pr, project: project, goal: "review")
    File.write(result_path, JSON.generate(status: "passed"))
    File.write(log_path, "boot\n")

    described_class.call(agent_run: review_run, repo_path:)

    expect(review_run.reload.verification_result).to eq({})
    expect(File).not_to exist(result_path)
    expect(File).not_to exist(log_path)
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-004
  it "preserves a captured application log written after the run was loaded" do
    stale_agent_run = AgentRun.find(agent_run.id)
    agent_run.project.update!(verification_enabled: true)
    agent_run.update!(status: "running")
    AgentRuns::CaptureApplicationLog.call(agent_run:, content: "captured while verifying")
    File.write(result_path, JSON.generate(status: "passed"))

    described_class.call(agent_run: stale_agent_run, repo_path:)

    expect(agent_run.reload.verification_result).to include(
      "status" => "passed",
      "app_log_tail" => "captured while verifying"
    )
  end

  it "preserves structured durable artifact metadata for manifest consumers" do
    File.write(result_path, JSON.generate(
      status: "passed",
      artifacts: [ report_artifact_payload ]
    ))

    described_class.call(agent_run:, repo_path:)

    expect(agent_run.reload.verification_result["artifacts"]).to eq([ normalized_report_artifact ])
  end

  # @spec LIVE-PREVIEW-010 LIVE-PREVIEW-011
  it "keeps agent-reported passes separate from recorder-owned commit and coverage evidence" do
    allow(ArtifactStorage).to receive(:configured?).and_return(false)
    File.write(result_path, JSON.generate(
      status: "passed",
      used_browser_tools: true,
      browser_steps: [ "Clicked save" ],
      acceptance_criteria: criterion_report
    ))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    result = agent_run.reload.verification_result
    expect(result).to include("status" => "passed", "reported_status" => "passed")
    expect(result.dig("evidence", "tested_commit")).to eq("a" * 40)
    expect_criterion_coverage(result)
    expect(result.dig("evidence", "limitations")).to include("agent_reported_browser_steps_are_not_observed_evidence")
  end

  # @spec LIVE-PREVIEW-013
  it "records a mechanically verified repository input without promoting semantic coverage" do
    path = File.join(repo_path, "spec", "system", "settings_spec.rb")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "RSpec.describe 'settings' do; end\n")
    digest = Digest::SHA256.file(path).hexdigest
    revision = commit_repository_file("spec/system/settings_spec.rb")
    payload = repository_receipt_payload(digest)
    payload.dig(:acceptance_criteria, 0, :verification, :inputs, 0)[:revision] = revision
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:, result_commit: revision)

    result = agent_run.reload.verification_result
    expect_verified_repository_receipt(result)
    expect(result.dig("evidence", "criterion_receipt_pilot")).to include(
      "false_claims_caught" => 0,
      "valid_claims_rejected" => { "state" => "unavailable", "reason" => "requires_human_adjudication" },
      "review_usefulness" => { "state" => "unavailable", "reason" => "requires_reviewer_feedback" }
    )
  end

  # @spec LIVE-PREVIEW-013
  it "accepts uppercase hexadecimal repository identities" do
    relative_path = "spec/system/settings_spec.rb"
    path = write_repository_file(relative_path, "RSpec.describe 'settings' do; end\n")
    revision = commit_repository_file(relative_path)
    payload = repository_receipt_payload(Digest::SHA256.file(path).hexdigest.upcase)
    input = payload.dig(:acceptance_criteria, 0, :verification, :inputs, 0)
    input[:revision] = revision.upcase
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:, result_commit: revision)

    receipt = input_receipt_for(agent_run.reload.verification_result)
    expect(receipt).to include("state" => "verified")
    expect(receipt.fetch("references").sole).to include("state" => "verified", "path" => relative_path)
  end

  # @spec LIVE-PREVIEW-013
  it "bounds repository input validation and retained receipts" do
    inputs = 21.times.map do |index|
      relative_path = "spec/system/settings_#{index}.rb"
      path = File.join(repo_path, relative_path)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "RSpec.describe 'settings #{index}' do; end\n")
      { type: "repository_file", path: relative_path, revision: "a" * 40, digest: Digest::SHA256.file(path).hexdigest }
    end
    payload = repository_receipt_payload(inputs.first.fetch(:digest))
    payload.dig(:acceptance_criteria, 0, :verification)[:inputs] = inputs
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    coverage = agent_run.reload.verification_result.dig("evidence", "coverage").sole
    expect(coverage.dig("reported_verification", "inputs").size).to eq(20)
    expect(coverage.dig("input_receipt", "references").size).to eq(20)
    expect(coverage.dig("input_receipt", "references").pluck("path")).not_to include("spec/system/settings_20.rb")
  end

  # @spec LIVE-PREVIEW-013
  it "rejects nested criterion input fields before persistence" do
    payload = repository_receipt_payload("0" * 64)
    payload.dig(:acceptance_criteria, 0, :verification)[:inputs] = [ {
      type: "repository_file",
      path: { payload: [ "x" * 3_000 ] },
      revision: [ "a" * 40 ],
      digest: { value: "0" * 64 }
    } ]
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    coverage = agent_run.reload.verification_result.dig("evidence", "coverage").sole
    expect(coverage.dig("reported_verification", "inputs").sole).to eq("type" => "repository_file")
    expect(coverage.dig("input_receipt", "references").sole).to include(
      "type" => "repository_file", "state" => "unavailable", "verdict_reason" => "repository_input_incomplete"
    )
    expect(coverage.to_json).not_to include("x" * 3_000)
  end

  # @spec LIVE-PREVIEW-013
  it "verifies repository content from the reviewed commit instead of dirty working-tree bytes" do
    relative_path = "spec/system/settings_spec.rb"
    committed_content = "RSpec.describe 'committed settings' do; end\n"
    path = write_repository_file(relative_path, committed_content)
    revision = commit_repository_file(relative_path)
    File.write(path, "RSpec.describe 'dirty settings' do; end\n")
    payload = repository_receipt_payload(Digest::SHA256.hexdigest(committed_content))
    payload.dig(:acceptance_criteria, 0, :verification, :inputs, 0)[:revision] = revision
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:, result_commit: revision)

    receipt = input_receipt_for(agent_run.reload.verification_result)
    expect(receipt).to include("state" => "verified")
    expect(receipt.fetch("references").sole).to include("state" => "verified", "path" => relative_path)
  end

  # @spec LIVE-PREVIEW-013
  it "labels fabricated, stale, external, and unsupported criterion inputs without issuing a receipt" do
    write_verification_result(
      status: "passed",
      acceptance_criteria: [ {
        id: "AC-1", status: "passed",
        verification: {
          kind: "unit_or_service_test", rationale: "Reported inputs.",
          inputs: [
            { type: "repository_file", path: "spec/missing_spec.rb", revision: "a" * 40, digest: "0" * 64 },
            { type: "repository_file", path: "spec/stale_spec.rb", revision: "b" * 40, digest: "0" * 64 },
            { type: "human_or_external", url: "https://example.test/report", reason: "provider confirmed" },
            { type: "test_run", command: "bin/rspec spec/services/x_spec.rb", result: "skipped" }
          ]
        }
      } ]
    )

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    receipt = input_receipt_for(agent_run.reload.verification_result)
    expect(receipt.fetch("state")).to eq("contradicted")
    expect(receipt.fetch("references").map { |reference| reference.fetch("state") }).to eq(%w[contradicted stale unavailable unavailable])
    expect(receipt.fetch("references").last).to include("verdict_reason" => "unsupported_input_type")
  end

  # @spec LIVE-PREVIEW-013
  it "redacts and bounds agent-supplied criterion text before persistence" do
    secret = "AKIAIOSFODNN7EXAMPLE"
    payload = repository_receipt_payload("0" * 64)
    add_secret_bearing_criterion_text(payload, secret)
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    result = agent_run.reload.verification_result
    expect_redacted_criterion_text(result)
    reported = result.dig("evidence", "coverage", 0, "reported_verification")
    expect(reported.values_at("kind", "reason")).to all(eq("Contains token [REDACTED:aws_key] inline"))
    expect(reported.fetch("references").sole.values_at("result", "reason")).to all(eq("Contains token [REDACTED:aws_key] inline"))
    expect(reported.dig("inputs", 0, "result")).to eq("Contains token [REDACTED:aws_key] inline")
    expect(result.to_json).not_to include(secret)
  end

  # @spec LIVE-PREVIEW-013
  it "reuses repository validation across criteria that cite the same input" do
    relative_path = "spec/system/settings_spec.rb"
    content = "RSpec.describe 'settings' do; end\n"
    write_repository_file(relative_path, content)
    revision = commit_repository_file(relative_path)
    input = {
      type: "repository_file", path: relative_path, revision: revision,
      digest: Digest::SHA256.hexdigest(content)
    }
    payload = repository_receipt_payload(input.fetch(:digest))
    payload.dig(:acceptance_criteria, 0, :verification)[:inputs] = [ input ]
    payload[:acceptance_criteria] << payload.fetch(:acceptance_criteria).sole.deep_dup.merge(id: "AC-2")
    allow(Open3).to receive(:popen2e).and_call_original
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:, result_commit: revision)

    expect(Open3).to have_received(:popen2e).with("git", "-C", repo_path, "show", "#{revision}:#{relative_path}").once
    receipts = agent_run.reload.verification_result.dig("evidence", "coverage").pluck("input_receipt")
    expect(receipts.pluck("state")).to eq(%w[verified verified])
  end

  # @spec LIVE-PREVIEW-013
  it "bounds distinct repository validation work across the complete result" do
    input_count = described_class::MAX_REPOSITORY_INPUT_VALIDATIONS + 1
    git_status = instance_double(Process::Status, success?: false)
    wait_thread = instance_double(Thread, value: git_status)
    allow(Open3).to receive(:popen2e).and_yield(StringIO.new, StringIO.new, wait_thread)
    write_verification_result(status: "passed", acceptance_criteria: repository_input_criteria(input_count))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    expect(Open3).to have_received(:popen2e)
      .with("git", "-C", repo_path, "show", anything)
      .exactly(described_class::MAX_REPOSITORY_INPUT_VALIDATIONS).times
    references = agent_run.reload.verification_result.dig("evidence", "coverage").flat_map do |criterion|
      criterion.dig("input_receipt", "references")
    end
    expect(references.last).to include(
      "state" => "unavailable", "verdict_reason" => "repository_validation_limit_exceeded"
    )
  end

  # @spec LIVE-PREVIEW-013
  it "records a criterion whose cited text splits a multi-byte character at the byte cap" do
    payload = repository_receipt_payload("0" * 64)
    payload.dig(:acceptance_criteria, 0, :verification)[:rationale] = "a" * 1_999 + "é"
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    coverage = agent_run.reload.verification_result.dig("evidence", "coverage").sole
    expect(coverage.dig("reported_verification", "rationale")).to be_valid_encoding
    expect(coverage.dig("input_receipt", "state")).to eq("contradicted")
  end

  # @spec LIVE-PREVIEW-013
  it "resolves the reviewed revision once per recording" do
    git_status = instance_double(Process::Status, success?: true)
    allow(Open3).to receive(:capture2e).and_return([ "a" * 40, git_status ])
    inputs = 5.times.map do |index|
      relative_path = "spec/system/settings_#{index}.rb"
      path = write_repository_file(relative_path, "RSpec.describe 'settings' do; end\n")
      { type: "repository_file", path: relative_path, revision: "a" * 40, digest: Digest::SHA256.file(path).hexdigest }
    end
    payload = repository_receipt_payload(inputs.first.fetch(:digest))
    payload.dig(:acceptance_criteria, 0, :verification)[:inputs] = inputs
    write_verification_result(payload)

    described_class.call(agent_run:, repo_path:)

    expect(Open3).to have_received(:capture2e).with("git", "-C", repo_path, "rev-parse", "HEAD").once
    expect(agent_run.reload.verification_result.dig("evidence", "tested_commit")).to eq("a" * 40)
  end

  # @spec LIVE-PREVIEW-011
  it "persists criterion evidence without browser evidence when interactive verification is disabled" do
    project.update!(screenshot_settings: { "verification_enabled" => false })
    File.write(result_path, JSON.generate(
      status: "passed",
      app_url: "http://localhost:3000/settings",
      used_browser_tools: true,
      browser_steps: [ "Clicked save" ],
      acceptance_criteria: criterion_report
    ))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    result = agent_run.reload.verification_result
    expect(result).to include("status" => "passed", "reported_status" => "passed")
    expect_criterion_coverage(result)
    expect(result).not_to include("app_url", "used_browser_tools", "browser_steps")
    expect(result.dig("evidence", "runtime_configuration")).to be_nil
    expect(result.dig("evidence", "observed_artifacts")).to be_nil
  end

  # @spec LIVE-PREVIEW-011
  it "records missing criterion evidence when interactive verification is disabled" do
    project.update!(screenshot_settings: { "verification_enabled" => false })

    described_class.call(agent_run:, repo_path:)

    expect(agent_run.reload.verification_result).to include(
      "status" => "not_run",
      "reason" => "verification_result_missing"
    )
  end

  # @spec LIVE-PREVIEW-010
  it "retains reported criterion coverage when rebinding the result to the shipped commit" do
    File.write(result_path, JSON.generate(
      status: "passed",
      acceptance_criteria: [ { id: "AC-1", status: "passed", assertions: [ "Settings were saved" ] } ]
    ))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)
    described_class.call(
      agent_run:,
      repo_path:,
      fallback_result: agent_run.reload.verification_result,
      record_missing: false,
      result_commit: "b" * 40
    )

    result = agent_run.reload.verification_result
    expect(result["reported_acceptance_criteria"]).to include(hash_including("id" => "AC-1", "status" => "passed"))
    expect(result.dig("evidence", "tested_commit")).to eq("b" * 40)
    expect(result.dig("evidence", "coverage")).to include(
      hash_including("id" => "AC-1", "reported_status" => "passed", "state" => "unverified")
    )
  end

  # @spec LIVE-PREVIEW-013
  it "verifies a run-owned artifact cited by the path the agent wrote" do
    retain_app_log(artifact_receipt_payload(path: AgentRuns::VerificationPrompt::APP_LOG_PATH))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    receipt = input_receipt_for(agent_run.reload.verification_result)
    expect(receipt).to include("state" => "verified")
    expect(receipt.fetch("references").sole).to include(
      "path" => AgentRuns::VerificationPrompt::APP_LOG_PATH, "state" => "verified", "provenance" => "recorder"
    )
  end

  # @spec LIVE-PREVIEW-013
  it "contradicts an artifact the recorder observed but could not retain" do
    allow(ArtifactStorage).to receive(:configured?).and_return(false)
    write_verification_result(artifact_receipt_payload(path: AgentRuns::VerificationPrompt::APP_LOG_PATH))
    File.write(log_path, "request completed\n")

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    receipt = input_receipt_for(agent_run.reload.verification_result)
    expect(receipt).to include("state" => "contradicted")
    expect(receipt.fetch("references").sole).to include("verdict_reason" => "artifact_not_retained")
  end

  # @spec LIVE-PREVIEW-013
  it "keeps an artifact the recorder never observed unavailable" do
    write_verification_result(artifact_receipt_payload(path: AgentRuns::VerificationPrompt::APP_LOG_PATH))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    receipt = input_receipt_for(agent_run.reload.verification_result)
    expect(receipt).to include("state" => "unavailable")
    expect(receipt.fetch("references").sole).to include("verdict_reason" => "artifact_not_recorder_owned")
  end

  # @spec LIVE-PREVIEW-013
  it "requires every supplied artifact identifier to match the retained artifact" do
    retain_app_log(artifact_receipt_payload(
      path: AgentRuns::VerificationPrompt::APP_LOG_PATH,
      storage_key: "screenshots/another-run/app.log"
    ))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    receipt = input_receipt_for(agent_run.reload.verification_result)
    expect(receipt).to include("state" => "unavailable")
    expect(receipt.fetch("references").sole).to include("verdict_reason" => "artifact_not_recorder_owned")
  end

  # @spec LIVE-PREVIEW-013
  it "marks an artifact receipt stale when rebinding after transient files are cleaned up" do
    retain_app_log(artifact_receipt_payload(path: AgentRuns::VerificationPrompt::APP_LOG_PATH))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)
    first_result = agent_run.reload.verification_result
    expect(input_receipt_for(first_result)).to include("state" => "verified")

    described_class.call(
      agent_run:,
      repo_path:,
      fallback_result: first_result,
      record_missing: false,
      result_commit: "b" * 40
    )

    receipt = input_receipt_for(agent_run.reload.verification_result)
    expect(receipt).to include(
      "state" => "stale",
      "references" => [ hash_including(
        "path" => AgentRuns::VerificationPrompt::APP_LOG_PATH,
        "state" => "stale", "verdict_reason" => "artifact_revision_does_not_match_reviewed_head"
      ) ]
    )
  end

  it "preserves retained artifact observations across repeated post-push recording" do # @spec LIVE-PREVIEW-010
    retain_app_log(artifact_receipt_payload(path: AgentRuns::VerificationPrompt::APP_LOG_PATH))
    result = described_class.call(agent_run: agent_run, repo_path: repo_path, result_commit: "a" * 40)

    2.times do
      result = described_class.call(agent_run: agent_run, repo_path: repo_path,
        fallback_result: result, record_missing: false, result_commit: "b" * 40)

      expect(result.dig("evidence", "observed_artifacts"))
        .to include(hash_including("state" => "retained", "tested_commit" => "a" * 40))
      expect(input_receipt_for(result)).to include("state" => "stale")
    end
  end

  # @spec LIVE-PREVIEW-010
  it "rejects forged, missing, and repository-escaping reported artifact paths" do
    outside_path = File.join(Dir.tmpdir, "outside-verification-artifact.txt")
    File.write(outside_path, "outside")
    File.write(result_path, JSON.generate(
      status: "passed",
      artifacts: [
        { kind: "report", path: "missing.txt" },
        { kind: "report", path: outside_path },
        { kind: "report", storage_key: "screenshots/another-account/report.png" }
      ]
    ))

    described_class.call(agent_run:, repo_path:)

    assessments = agent_run.reload.verification_result.dig("evidence", "reported_artifact_assessments")
    expect(assessments.map { |entry| entry["state"] }).to contain_exactly("missing", "outside_repo", "untrusted_reference")
  ensure
    File.delete(outside_path) if File.exist?(outside_path)
  end

  # @spec LIVE-PREVIEW-010
  it "retains a bounded recorder-owned app log artifact with run-owned provenance" do
    storage = instance_double(ArtifactStorage, upload_io: "https://artifacts.test/verification.log")
    allow(ArtifactStorage).to receive_messages(configured?: true, new: storage)
    uploaded = nil
    allow(storage).to receive(:upload_io) { |io:, **_options| uploaded = io.read }
    File.write(result_path, JSON.generate(status: "failed", reason: "browser_assertion_failed"))
    File.write(log_path, "failed browser assertion AKIAIOSFODNN7EXAMPLE\n")

    described_class.call(agent_run:, repo_path:)

    artifact = agent_run.reload.verification_result.dig("evidence", "observed_artifacts").first
    expect(artifact).to include(
      "state" => "retained",
      "provenance" => "recorder",
      "kind" => "app_log",
      "agent_run_id" => agent_run.id
    )
    expect(artifact["storage_key"]).to include("verification/#{agent_run.id}")
    expect(uploaded).not_to include("AKIAIOSFODNN7EXAMPLE")
    expect(uploaded).to include("[REDACTED")
  end

  # @spec LIVE-PREVIEW-010
  it "rejects a symlinked recorder-owned app log without reading or uploading it" do
    outside_dir = Dir.mktmpdir("verification-log-outside")
    outside_path = File.join(outside_dir, File.basename(log_path))
    storage = instance_double(ArtifactStorage, upload_io: "https://artifacts.test/verification.log")
    allow(ArtifactStorage).to receive_messages(configured?: true, new: storage)
    File.write(outside_path, "host-only log\n")
    File.write(result_path, JSON.generate(status: "passed"))
    FileUtils.rm_rf(File.dirname(log_path))
    File.symlink(outside_dir, File.dirname(log_path))

    described_class.call(agent_run:, repo_path:)

    result = agent_run.reload.verification_result
    expect(storage).not_to have_received(:upload_io)
    expect(result["app_log_tail"]).to be_nil
    expect(result.dig("evidence", "observed_artifacts")).to include(hash_including("state" => "inaccessible"))
    expect(File).to exist(outside_path)
  ensure
    FileUtils.rm_rf(outside_dir) if outside_dir
  end

  # @spec LIVE-PREVIEW-010
  it "marks evidence stale when the run's reviewed commit differs from the tested commit" do
    agent_run.update!(result_commit_sha: "b" * 40)
    git_status = instance_double(Process::Status, success?: true)
    allow(Open3).to receive(:capture2e).and_return([ "c" * 40, git_status ])
    File.write(result_path, JSON.generate(status: "passed"))

    described_class.call(agent_run:, repo_path:, result_commit: "a" * 40)

    expect(agent_run.reload.verification_result.dig("evidence", "freshness")).to eq(
      "state" => "stale", "reason" => "run_result_commit_changed"
    )
  end

  it "stores only the last 40 lines from a larger app log" do
    File.write(result_path, JSON.generate(status: "passed"))
    File.write(log_path, Array.new(80) { |index| "line #{index + 1}\n" }.join)

    described_class.call(agent_run:, repo_path:)

    expected_tail = Array.new(40) { |index| "line #{index + 41}\n" }.join
    expect(agent_run.reload.verification_result).to include(
      "status" => "passed",
      "app_log_tail" => expected_tail,
      "app_log_truncated" => true
    )
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-001
  it "flags the persisted tail as complete when the agent log fits within the caps" do
    File.write(result_path, JSON.generate(status: "passed"))
    File.write(log_path, "single entry\n")

    described_class.call(agent_run:, repo_path:)

    expect(agent_run.reload.verification_result).to include("app_log_truncated" => false)
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-001
  it "flags the persisted tail as truncated when the byte cap stops the read" do
    File.write(result_path, JSON.generate(status: "passed"))
    File.write(log_path, "x" * (described_class::LOG_TAIL_MAX_BYTES + 1))

    described_class.call(agent_run:, repo_path:)

    expect(agent_run.reload.verification_result).to include(
      "app_log_truncated" => true,
      "app_log_tail" => "x" * described_class::LOG_TAIL_MAX_BYTES
    )
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-001
  it "bounds redacted content that expands beyond the log byte cap" do
    File.write(result_path, JSON.generate(status: "passed"))
    File.write(log_path, "a@b.co " * (described_class::LOG_TAIL_MAX_BYTES / 7))

    described_class.call(agent_run:, repo_path:)

    result = agent_run.reload.verification_result
    expect(result.fetch("app_log_tail").bytesize).to be <= described_class::LOG_TAIL_MAX_BYTES
    expect(result).to include("app_log_truncated" => true)
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-004
  it "falls back to the agent-captured `app_log_truncated` marker when no on-disk log is readable" do
    agent_run.update!(verification_result: {
      "app_log_tail" => "captured during verification",
      "app_log_truncated" => true,
      "app_log_recorded_at" => "2026-10-21T00:00:00Z"
    })
    File.write(result_path, JSON.generate(status: "passed"))

    described_class.call(agent_run:, repo_path:)

    expect(agent_run.reload.verification_result).to include(
      "app_log_tail" => "captured during verification",
      "app_log_truncated" => true,
      "app_log_recorded_at" => "2026-10-21T00:00:00Z"
    )
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-001
  it "redacts secrets before persisting the app log tail" do
    File.write(result_path, JSON.generate(status: "passed"))
    File.write(log_path, "boot token=super-secret-value\n")

    described_class.call(agent_run:, repo_path:)

    expect(agent_run.reload.verification_result.fetch("app_log_tail")).to include("[REDACTED")
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-001
  it "redacts active account credentials from the final app log tail" do
    credential = create(:integration_credential, account: agent_run.project.account, secret: "stagingpassword")
    File.write(result_path, JSON.generate(status: "passed"))
    File.write(log_path, "upstream denied credential: #{credential.secret}\n")

    described_class.call(agent_run:, repo_path:)

    persisted_log = agent_run.reload.verification_result.fetch("app_log_tail")
    expect(persisted_log).to include("[REDACTED:known_secret]")
    expect(persisted_log).not_to include(credential.secret)
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-004
  it "retains the active-run captured log when the final log file is unavailable" do
    agent_run.update!(verification_result: {
      "app_log_tail" => "captured during verification",
      "app_log_recorded_at" => "2026-10-21T00:00:00Z"
    })
    File.write(result_path, JSON.generate(status: "passed"))

    described_class.call(agent_run:, repo_path:)

    expect(agent_run.reload.verification_result).to include(
      "app_log_tail" => "captured during verification",
      "app_log_recorded_at" => "2026-10-21T00:00:00Z"
    )
  end

  # @spec OBSERVABILITY-APP-DIAGNOSTICS-004
  it "retains the active-run captured log on the apple-gate path when the agent wrote no result" do
    FeatureFlags.enable!(:apple_verification_workers, project:)
    project.update!(apple_verification_mode: "on_demand")
    revision = create(:apple_verification_workflow_revision, :approved, project:,
      lifecycle_gate: "pull_request_verification", required_checks: %w[ios-app.tests])
    agent_run.update!(verification_result: {
      "app_log_tail" => "captured during verification",
      "app_log_recorded_at" => "2026-10-21T00:00:00Z", "app_log_truncated" => true
    })

    described_class.call(agent_run:, repo_path:)

    result = agent_run.reload.verification_result
    expect(result).to include(
      "app_log_tail" => "captured during verification",
      "app_log_recorded_at" => "2026-10-21T00:00:00Z", "app_log_truncated" => true
    )
    expect(result).to include("status" => "not_run", "reason" => "apple_verification_pending")
  end

  it "records a fallback status when no verification result file exists" do
    described_class.call(
      agent_run:,
      repo_path:,
      fallback_result: { "status" => "skipped", "reason" => "app_start_command_unavailable" }
    )

    expect(agent_run.reload.verification_result).to include(
      "status" => "skipped",
      "reason" => "app_start_command_unavailable"
    )
  end

  it "retains setup-failure evidence with the run revision and observation time" do
    agent_run.update!(base_commit_sha: "checkout-sha")

    described_class.call(
      agent_run:,
      repo_path:,
      fallback_result: { "status" => "skipped", "reason" => "app_start_command_unavailable" }
    )

    evidence = agent_run.reload.verification_result.fetch("readiness_observation")
    expect(evidence).to include(
      "reason" => "app_start_command_unavailable",
      "agent_run_id" => agent_run.id,
      "checkout_revision" => "checkout-sha"
    )
    expect(evidence.fetch("observed_at")).to be_present
  end

  it "keeps a browser outage run-scoped rather than treating it as readiness evidence" do
    described_class.call(
      agent_run:,
      repo_path:,
      fallback_result: { "status" => "skipped", "reason" => "browser_unavailable" }
    )

    result = agent_run.reload.verification_result
    expect(result.fetch("reason")).to eq("browser_unavailable")
    expect(result).not_to have_key("readiness_observation")
  end

  it "overwrites an existing verification result when a newer result file exists" do
    agent_run.update!(verification_result: { "status" => "failed", "reason" => "stale" })
    File.write(result_path, JSON.generate(status: "passed", summary: "Verified after resume."))

    described_class.call(agent_run:, repo_path:)

    expect(agent_run.reload.verification_result).to include(
      "status" => "passed",
      "summary" => "Verified after resume."
    )
  end
end
