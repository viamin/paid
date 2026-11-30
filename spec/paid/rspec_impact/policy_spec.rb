# frozen_string_literal: true

require "spec_helper"
require "json"
require_relative "../../../scripts/lib/rspec_impact"

RSpec.describe Paid::RspecImpact::Policy, :no_db do
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:policy) do
    described_class.new(JSON.parse(File.read(File.join(root, ".github/test-impact-policy.json"))))
  end

  # @spec TEST-SUITE-046
  it "retains contracts whose source inputs run outside the parent trace" do
    contracts = %w[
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
end
