# frozen_string_literal: true

require "rails_helper"
require "psych"

class ProductionImageWorkflowFile < Pathname
end

# @spec PROD-CONFIG-007
RSpec.describe ProductionImageWorkflowFile, :no_db do
  let(:workflow) do
    Psych.safe_load_file(Rails.root.join(".github/workflows/production-image.yml"), aliases: true)
  end

  let(:trigger) { workflow.fetch("on", workflow[true]) }

  it "builds the root Dockerfile from the repository context" do
    build_step = workflow.fetch("jobs").fetch("production-image").fetch("steps").find do |step|
      step.fetch("uses", "").start_with?("docker/build-push-action@")
    end

    expect(build_step.fetch("with")).to include("context" => ".", "file" => "./Dockerfile")
  end

  it "rebuilds the image for every pull request change, covering the Dockerfile's whole-tree copy" do
    expect(Rails.root.join("Dockerfile").read.lines).to include("COPY . .\n")
    expect(trigger.fetch("pull_request")).not_to have_key("paths")
  end
end
