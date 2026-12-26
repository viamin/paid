# frozen_string_literal: true

require "spec_helper"
require "json"
require_relative "../../../scripts/lib/rspec_impact"

RSpec.describe Paid::RspecImpact::Policy, :no_db do
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:policy) do
    described_class.new(JSON.parse(File.read(File.join(root, ".github/test-impact-policy.json"))))
  end

  # @spec TEST-SUITE-046 TEST-SUITE-057
  it "retains contracts whose source inputs run outside the parent trace" do
    contracts = %w[
      spec/services/llm/request_trace_lifetime_spec.rb
      spec/services/automation/operations/contract_catalog_spec.rb
      spec/services/config/production_validator_spec.rb
      spec/requests/apple_verification/setup_guide_spec.rb
      spec/services/screenshots/detect_ui_changes_spec.rb
      spec/services/apple_verification/live_validation/suite_plan_spec.rb
      spec/services/review_dependency_images/prepare_spec.rb
      spec/services/staged_closeout_adoption/mappings_eligibility_spec.rb
      spec/services/trusted_measurements/run_check_spec.rb
      spec/services/trusted_measurements/checks/worker_adoption_spec.rb
    ]
    scope = contracts.select { |path| File.file?(File.join(root, path)) }
    expect(policy.always_run(scope)).to match_array(contracts)
  end

  # @spec TEST-SUITE-047
  it "accepts selective policy only with reviewed go and recovery evidence" do
    accepted = policy.data.merge("mode" => "selective", "source_inspection_audit_complete" => true,
      "selective_acceptance" => { "decision" => "go", "shadow_revision" => "a" * 40, "recovery_revision" => "b" * 40,
        "recovery_mode" => "manual", "evidence" => "docs/trial.md" })

    expect(described_class.new(accepted)).to be_selective
    expect(described_class.new(policy.data.merge("mode" => "shadow"))).not_to be_selective
    [ accepted.merge("source_inspection_audit_complete" => false),
      accepted.merge("selective_acceptance" => { "decision" => "no-go" }),
      accepted.merge("selective_acceptance" => accepted.fetch("selective_acceptance").merge("recovery_revision" => "unknown")) ].each do |settings|
      expect { described_class.new(settings) }.to raise_error(Paid::RspecImpact::Unavailable, "invalid_policy")
    end
  end

  # @spec TEST-SUITE-047
  it "rejects missing or unsupported trial failure handling" do
    acceptance = policy.data.fetch("selective_acceptance")
    invalid = [ acceptance.except("recovery_mode") ] + [ nil, "", "manul", "automatic", false, {} ].map do |mode|
      acceptance.merge("recovery_mode" => mode)
    end

    invalid.each do |value|
      expect { described_class.new(policy.data.merge("selective_acceptance" => value)) }
        .to raise_error(Paid::RspecImpact::Unavailable, "invalid_policy")
    end
  end

  # @spec TEST-SUITE-047
  it "rejects missing or unsafe trial evidence references" do
    acceptance = policy.data.fetch("selective_acceptance")
    paths = [ nil, "", "../trial.md", "docs/../trial.md", "https://example.test/trial.md", [] ]
    invalid = [ acceptance.except("evidence") ] + paths.map do |path|
      acceptance.merge("evidence" => path)
    end

    invalid.each do |value|
      expect { described_class.new(policy.data.merge("selective_acceptance" => value)) }
        .to raise_error(Paid::RspecImpact::Unavailable, "invalid_policy")
    end
  end
end
