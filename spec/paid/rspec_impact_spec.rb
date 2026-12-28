# frozen_string_literal: true

require "spec_helper"
require "json"
require_relative "../../scripts/lib/rspec_impact"

RSpec.describe Paid::RspecImpact do
  let(:policy) { described_class::Policy.new("mode" => "shadow", "max_age_seconds" => 604_800,
    "required_workflows" => { ".github/workflows/ci.yml" => [ "test" ], ".github/workflows/system_tests.yml" => [ "system" ] },
    "always_run" => [ "spec/config/**/*_spec.rb" ], "source_inspection_audit_complete" => false) }

  # @spec TEST-SUITE-035 TEST-SUITE-038
  it "keeps shadow execution full and refuses an implicit selective mode" do
    expect(policy.enabled?).to be(true)
    expect(policy.full_verification_required?).to be(true)
    expect { described_class::Policy.new(policy.data.merge("mode" => "selective")) }
      .to raise_error(described_class::Unavailable, "invalid_policy")
    expect(described_class::Policy.new(policy.data.merge("mode" => "disabled")).enabled?).to be(false)
  end

  # @spec TEST-SUITE-035
  it "requires full verification for passive and shared inputs" do
    %w[db/schema.rb config/routes.rb Gemfile.lock spec/factories/projects.rb spec/fixtures/items.json spec/support/fixture.json
      app/javascript/app.js app/views/README.md docs/design.md scripts/check.rb].each do |path|
      expect(policy.conservative?([ path ])).to be(true), path
    end
    expect(policy.conservative?(%w[app/models/project.rb lib/query.rb spec/models/project_spec.rb])).to be(false)
  end

  # @spec TEST-SUITE-060
  it "maps application templates and Ruby test support through prediction" do
    expect(policy.conservative?(%w[app/views/items/show.html.erb app/views/layouts/mailer.text.erb spec/support/item_helpers.rb])).to be(false)
  end

  def proof_client(overrides = {})
    runs = [ { "id" => 41, "run_attempt" => 2, "path" => ".github/workflows/ci.yml", "head_sha" => "a" * 40,
      "head_branch" => "main", "event" => "push", "status" => "completed", "conclusion" => "success",
      "repository" => { "full_name" => "viamin/paid" } },
      { "id" => 42, "run_attempt" => 1, "path" => ".github/workflows/system_tests.yml", "head_sha" => "a" * 40,
        "head_branch" => "main", "event" => "push", "status" => "completed", "conclusion" => "success",
        "repository" => { "full_name" => "viamin/paid" } } ]
    runs.first.merge!(overrides)
    client = Object.new
    client.define_singleton_method(:runs) { |_sha| runs }
    client.define_singleton_method(:jobs) { |run| [ { "name" => run.fetch("id") == 41 ? "test" : "system", "conclusion" => "success", "status" => "completed" } ] }
    client
  end

  # @spec TEST-SUITE-032
  it "requires exact main push and full aggregate job evidence" do
    proof = described_class::Verification.new(client: proof_client, policy: policy, repo: "viamin/paid", branch: "main")
    expect(proof.call("a" * 40).map { |run| run.fetch("id") }).to eq([ 41, 42 ])
    [ { "head_sha" => "b" * 40 }, { "head_branch" => "feature" }, { "event" => "pull_request" },
      { "conclusion" => "skipped" }, { "status" => "in_progress" }, { "repository" => { "full_name" => "fork/paid" } } ].each do |change|
      verifier = described_class::Verification.new(client: proof_client(change), policy: policy, repo: "viamin/paid", branch: "main")
      expect { verifier.call("a" * 40) }.to raise_error(described_class::Unavailable)
    end
  end

  # @spec TEST-SUITE-032
  it "does not let workflow success hide skipped full test jobs" do
    client = proof_client
    client.define_singleton_method(:jobs) { |_run| [ { "name" => "test", "status" => "completed", "conclusion" => "skipped" } ] }
    verifier = described_class::Verification.new(client: client, policy: policy, repo: "viamin/paid", branch: "main")
    expect { verifier.call("a" * 40) }.to raise_error(described_class::Unavailable, "full_job_unverified")
  end

  # @spec TEST-SUITE-032
  it "rejects a newer failed attempt instead of using older green proof" do
    client = proof_client("run_attempt" => 3, "conclusion" => "failure")
    verifier = described_class::Verification.new(client: client, policy: policy, repo: "viamin/paid", branch: "main")
    expect { verifier.call("a" * 40) }.to raise_error(described_class::Unavailable)
  end

  # @spec TEST-SUITE-037
  it "reports missed failing files and treats absent full results as unknown" do
    plan = { "status" => "selected", "spec_files" => [ "spec/a_spec.rb" ], "scope" => [ "spec/a_spec.rb", "spec/b_spec.rb" ] }
    report = { "examples" => [ { "id" => "./spec/b_spec.rb[1:1]", "file_path" => "./spec/b_spec.rb", "status" => "failed" } ],
      "summary" => { "duration" => 5, "example_count" => 1, "failure_count" => 1, "errors_outside_of_examples_count" => 0 } }
    result = described_class.report(plan, [ report ], expected_count: 1)
    expect(result).to include("missed_failing_files" => [ "spec/b_spec.rb" ], "failure_evidence" => "observed")
    expect(described_class.report(plan, [])).to include("failure_evidence" => "unknown")
    expect(result).not_to have_key("saved_seconds")
    expect(result.fetch("missed_failing_file_fraction")).to eq(1.0)
    incomplete = report.merge("summary" => report.fetch("summary").merge("example_count" => 2))
    expect(described_class.report(plan, [ incomplete ], expected_count: 1)).to include("failure_evidence" => "unknown", "missed_failing_file_fraction" => nil)
  end

  # @spec TEST-SUITE-037
  it "attributes shared-example failures to their originating selected spec" do
    plan = { "spec_files" => [ "spec/a_spec.rb" ], "scope" => [ "spec/a_spec.rb", "spec/b_spec.rb" ] }
    report = { "examples" => [ { "id" => "./spec/a_spec.rb[1:2]",
      "file_path" => "./spec/support/shared_examples/contract.rb", "status" => "failed" } ],
      "summary" => { "duration" => 1, "example_count" => 1, "failure_count" => 1, "errors_outside_of_examples_count" => 0 } }

    expect(described_class.report(plan, [ report ], expected_count: 1)).to include(
      "observed_failing_files" => [ "spec/a_spec.rb" ], "missed_failing_files" => [],
      "missed_failing_file_fraction" => 0.0, "failure_evidence" => "observed"
    )
  end

  # @spec TEST-SUITE-037
  it "keeps missing, malformed and out-of-scope example identities unknown" do
    plan = { "spec_files" => [ "spec/a_spec.rb" ], "scope" => [ "spec/a_spec.rb" ] }
    [ nil, 17, "./spec/a_spec.rb", "./spec/a_spec.rb[0]", "./spec/other_spec.rb[1:1]" ].each do |id|
      report = { "examples" => [ { "id" => id, "file_path" => "./spec/a_spec.rb", "status" => "failed" } ],
        "summary" => { "duration" => 1, "example_count" => 1, "failure_count" => 1, "errors_outside_of_examples_count" => 0 } }

      expect(described_class.report(plan, [ report ], expected_count: 1)).to include(
        "failure_evidence" => "unknown", "missed_failing_file_fraction" => nil
      )
    end
  end
end
