# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "digest"
require_relative "../../scripts/lib/rspec_impact/results"

RSpec.describe Paid::RspecImpact, :no_db do
  let(:root) { Dir.mktmpdir("impact-results") }
  let(:scope) { %w[a b c d e].map { |name| "spec/#{name}_spec.rb" } }
  let(:context) do
    { "event_name" => "pull_request", "candidate_sha" => "a" * 40, "pr_head_sha" => "b" * 40,
      "base_sha" => "c" * 40, "policy_sha" => "c" * 40, "base_ref" => "main", "run_id" => "51", "attempt" => "1", "pr_number" => "2" }
  end
  let(:digest) { "d" * 64 }
  let(:plan) do
    { "status" => "selected", "execution_scope" => "selected", "full_verification_required" => false,
      "rollout_blockers" => [], "context" => context, "scope" => scope, "spec_files" => [ scope.first ] }
  end
  let(:receipts) { evidence("selected").first }
  let(:reports) { evidence("selected").last }

  around do |example|
    FileUtils.mkdir_p(File.join(root, "spec"))
    scope.each { |path| File.write(File.join(root, path), "# example\n") }
    example.run
  ensure
    FileUtils.remove_entry(root)
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PAID_TIA_DISABLED").and_return(nil)
    allow(ENV).to receive(:[]).with("RSPEC_IMPACT_DISABLED").and_return(nil)
    allow(ENV).to receive(:[]).with("PAID_TIA_SELECTIVE_ENABLED").and_return("true")
  end

  def reporter(files)
    rows = files.map { |path| { "id" => "./#{path}[1:1]", "file_path" => "./#{path}", "status" => "passed" } }
    { "examples" => rows, "summary" => { "example_count" => rows.size, "failure_count" => 0,
      "pending_count" => 0, "errors_outside_of_examples_count" => 0, "duration" => 0.1 } }
  end

  def evidence(kind, count: 5)
    records = []
    results = {}
    Paid::RspecShards.partition(root:, count:).each_with_index do |files, index|
      files &= plan.fetch("spec_files") if kind == "selected"
      records << { "format_version" => 1, "index" => index, "count" => count, "context" => context,
        "scope" => kind, "spec_files" => files, "plan_sha256" => digest, "pid" => 100 + index,
        "status" => files.empty? ? "empty" : "reported", "exit_status" => files.empty? ? 0 : nil,
        "executed_spec_files" => files }
      unless files.empty?
        results[index] = JSON.generate(reporter(files))
        records.last["report_sha256"] = Digest::SHA256.hexdigest(results.fetch(index))
      end
    end
    [ records, results ]
  end

  def verify(**options)
    described_class.verify_execution(root:, plan:, context:, receipts:, reports:,
      expected_scope: "selected", digest:, process_success: true, **options)
  end

  def verify_hosted(records, results, **options)
    described_class.verify_execution_evidence(partitions: Paid::RspecShards.partition(root: root, count: 5),
      context: context, receipts: records, reports: results, expected_scope: "full",
      digest: nil, process_success: true, **options)
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "verifies provider-backed partitions without consulting a local checkout" do
    records, results = evidence("full")
    expect(verify_hosted(records, results)).to include("example_count" => 5, "full_rspec_execution_complete" => true)
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "uses scoped example IDs for ownership when shared definitions live in support" do
    records, results = evidence("full")
    report = JSON.parse(results.fetch(0))
    report.fetch("examples").first["file_path"] = "./spec/support/shared_examples.rb"
    results[0] = JSON.generate(report)
    records[0]["report_sha256"] = Digest::SHA256.hexdigest(results.fetch(0))

    expect(verify_hosted(records, results)).to include("example_count" => 5)
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "rejects a validly hashed report containing another shard's example" do
    records, results = evidence("full")
    report = JSON.parse(results.fetch(0))
    report.fetch("examples").first["id"] = "./#{records.fetch(1).fetch('spec_files').first}[1:99]"
    results[0] = JSON.generate(report)
    records[0]["report_sha256"] = Digest::SHA256.hexdigest(results.fetch(0))

    expect { verify_hosted(records, results) }.to raise_error(described_class::Unavailable, /coverage/)
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "rejects setup-only reports even when receipts claim all files executed" do
    records, results = evidence("full")
    results[0] = JSON.generate(reporter([]))
    records[0]["report_sha256"] = Digest::SHA256.hexdigest(results.fetch(0))

    expect { verify_hosted(records, results) }.to raise_error(described_class::Unavailable, /coverage/)
  end

  # @spec HOSTED-CI-EVIDENCE-003
  it "rejects a provider receipt from a different attempt" do
    records, results = evidence("full")
    records[0]["context"] = context.merge("attempt" => "2")

    expect { verify_hosted(records, results) }.to raise_error(described_class::Unavailable, /receipt/)
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "checks an explicitly supplied full-plan digest against every receipt" do
    records, results = evidence("full")
    records[0]["plan_sha256"] = "f" * 64

    expect { verify_hosted(records, results, digest: digest) }
      .to raise_error(described_class::Unavailable, /plan_digest/)
  end

  # @spec HOSTED-CI-EVIDENCE-005 HOSTED-CI-EVIDENCE-006
  it "reports approved zero-example files explicitly without counting them as passes" do
    records, results = evidence("full")
    path = records.first.fetch("spec_files").first
    results[0] = JSON.generate(reporter([]))
    records[0]["report_sha256"] = Digest::SHA256.hexdigest(results.fetch(0))

    expect(verify_hosted(records, results, zero_example_files: [ path ]))
      .to include("example_count" => 4, "passed_example_count" => 4, "zero_example_spec_files" => [ path ])
  end

  # @spec HOSTED-CI-EVIDENCE-006
  it "observes failed report identities without granting successful execution authority" do
    records, results = evidence("full")
    report = JSON.parse(results.fetch(0))
    report.fetch("examples").first["status"] = "failed"
    report.fetch("summary")["failure_count"] = 1
    results[0] = JSON.generate(report)
    records[0]["report_sha256"] = Digest::SHA256.hexdigest(results.fetch(0))

    expect(described_class.observe_execution_evidence(partitions: Paid::RspecShards.partition(root: root, count: 5),
      context: context, receipts: records, reports: results, expected_scope: "full", digest: digest))
      .to include("failed_example_count" => 1, "failed_example_ids" => [ "./spec/a_spec.rb[1:1]" ],
        "full_rspec_execution_complete" => false, "execution_authority_verified" => false)
  end

  # @spec HOSTED-CI-EVIDENCE-006
  it "keeps pending identities explicit rather than reporting only a count" do
    report = JSON.parse(reports.fetch(0))
    report.fetch("examples").first["status"] = "pending"
    report.fetch("summary")["pending_count"] = 1
    bytes = JSON.generate(report)
    records = [ receipts.first.merge("report_sha256" => Digest::SHA256.hexdigest(bytes)), *receipts.drop(1) ]

    expect(verify(receipts: records, reports: { 0 => bytes }))
      .to include("pending_example_ids" => [ "./spec/a_spec.rb[1:1]" ], "pending_example_ids_truncated" => false)
  end

  # @spec TEST-SUITE-058
  it "verifies every selected file with one, two or five planned receipts" do
    [ 1, 2, 5 ].each do |count|
      records, results = evidence("selected", count:)
      expect(verify(count:, receipts: records, reports: results)).to include("shard_count" => count, "example_count" => 1)
    end
  end

  # @spec TEST-SUITE-058
  it "rejects mixed-count receipts and reduced-count full-suite claims" do
    records, results = evidence("selected", count: 1)
    expect { verify(count: 2, receipts: records, reports: results) }.to raise_error(described_class::Unavailable)
    expect { verify(count: 1, receipts: records, reports: results, expected_scope: "full") }.to raise_error(described_class::Unavailable)
  end

  # @spec TEST-SUITE-048
  it "accepts complete selected execution with explicit empty legs without claiming full evidence" do
    expect(verify).to include("scope" => "selected", "example_count" => 1,
      "coverage_indices" => [ 0 ], "full_rspec_execution_complete" => false, "missed_failure_evidence" => "unknown")
  end

  # @spec TEST-SUITE-048
  it "requires all five full reports for full RSpec evidence" do
    records, results = evidence("full")

    expect(verify(plan: nil, receipts: records, reports: results, expected_scope: "full"))
      .to include("scope" => "full", "example_count" => 5, "coverage_indices" => [ 0, 1, 2, 3, 4 ], "full_rspec_execution_complete" => true)
  end

  # @spec TEST-SUITE-048
  it "rejects missing, duplicate, stale, mixed-scope and unfinished receipt evidence" do
    replacements = [ receipts.drop(1), receipts + [ receipts.first ],
      [ receipts[0], receipts[1], receipts[1], *receipts.drop(3) ],
      [ receipts.first.merge("context" => context.merge("attempt" => "2")), *receipts.drop(1) ],
      [ receipts.first.merge("scope" => "full"), *receipts.drop(1) ],
      [ receipts.first.merge("status" => "started"), *receipts.drop(1) ],
      [ receipts.first.merge("executed_spec_files" => []), *receipts.drop(1) ],
      [ receipts.first.merge("plan_sha256" => "f" * 64), *receipts.drop(1) ] ]

    replacements.each { |records| expect { verify(receipts: records) }.to raise_error(described_class::Unavailable) }
  end

  # @spec TEST-SUITE-048
  it "rejects failed, incomplete, missing or unexpected reporter evidence" do
    report = JSON.parse(reports.fetch(0))
    invalid = [ {}, reports.merge(1 => JSON.generate(reporter([]))),
      { 0 => JSON.generate(report.merge("summary" => report.fetch("summary").merge("failure_count" => 1))) },
      { 0 => JSON.generate(report.merge("summary" => report.fetch("summary").merge("example_count" => 2))) } ]

    invalid.each do |results|
      records = receipts.map do |record|
        results.key?(record.fetch("index")) ? record.merge("report_sha256" => Digest::SHA256.hexdigest(results.fetch(record.fetch("index")))) : record
      end
      expect { verify(reports: results, receipts: records) }.to raise_error(described_class::Unavailable)
    end
  end

  # @spec TEST-SUITE-048
  it "rejects reporter bytes that differ from the receipt even when their JSON remains valid" do
    expect { verify(reports: reports.transform_values { |bytes| bytes + " " }) }.to raise_error(described_class::Unavailable)
  end

  # @spec TEST-SUITE-048
  it "keeps pending examples distinct from passed examples" do
    report = JSON.parse(reports.fetch(0))
    report.fetch("examples").first["status"] = "pending"
    report.fetch("summary")["pending_count"] = 1
    bytes = JSON.generate(report)
    records = [ receipts.first.merge("report_sha256" => Digest::SHA256.hexdigest(bytes)), *receipts.drop(1) ]

    expect(verify(receipts: records, reports: { 0 => bytes }))
      .to include("example_count" => 1, "passed_example_count" => 0, "pending_count" => 1)
  end

  # @spec TEST-SUITE-048
  it "does not treat an after-suite receipt as a successful process outcome" do
    expect { verify(process_success: false) }.to raise_error(described_class::Unavailable)
  end
end
