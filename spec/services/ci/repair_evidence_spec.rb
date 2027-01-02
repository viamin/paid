# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ci::RepairEvidence do
  # @spec FOCUSED-RUN-023
  it "retains a bounded provider verification command with check evidence" do
    checks = [ { id: 7, name: "RSpec", app_slug: "github-actions", conclusion: "failure",
                 output_text: "Temporal native bridge missing", verification_command: "bundle exec rspec spec/temporal" } ]

    expect(described_class.call(checks)).to include(
      hash_including("name" => "RSpec", "verification_command" => "bundle exec rspec spec/temporal")
    )
  end

  # @spec FOCUSED-RUN-023
  it "resolves the single verification command shared by the failed checks" do
    checks = [ { id: 7, name: "rspec", conclusion: "failure", verification_command: "bundle exec rspec" },
               { id: 8, name: "rubocop", conclusion: "failure", verification_command: "bundle exec rspec" } ]

    expect(described_class.verification_command(checks)).to eq("bundle exec rspec")
  end

  # @spec FOCUSED-RUN-023
  it "returns no command when the failed checks disagree or carry none" do
    expect(described_class.verification_command([ { id: 7, conclusion: "failure" } ])).to be_nil
    expect(described_class.verification_command([
      { id: 7, conclusion: "failure", verification_command: "bundle exec rspec" },
      { id: 8, conclusion: "failure", verification_command: "bundle exec rubocop" }
    ])).to be_nil
  end

  # @spec FOCUSED-RUN-023
  it "reads the command only from the provider's documented verification_command key" do
    checks = [ { id: 7, name: "rspec", conclusion: "failure", test_command: "bundle exec rspec" },
               { id: 8, name: "rubocop", conclusion: "failure", command: "bundle exec rubocop" } ]

    expect(described_class.verification_command(checks)).to be_nil
    expect(described_class.call(checks).map { |evidence| evidence["verification_command"] }).to all(be_nil)
  end

  # @spec FOCUSED-RUN-023
  it "rejects an unbounded command" do
    expect(described_class.bounded_command?("bundle exec rspec\nrm -rf /")).to be(false)
    expect(described_class.bounded_command?("bundle exec rspec")).to be(true)
  end
end
