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
end
