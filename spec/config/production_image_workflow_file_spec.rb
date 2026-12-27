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

  # Files the Dockerfile copies from the build context. The whole-tree copy and
  # the copies that read an earlier stage are not context paths.
  let(:context_sources) do
    Rails.root.join("Dockerfile").read.lines.filter_map do |line|
      next unless line.start_with?("COPY ")

      tokens = line.split.drop(1)
      next if tokens.any? { |token| token.start_with?("--from=") }

      tokens.reject! { |token| token.start_with?("--") }
      sources = tokens[0..-2]
      next if sources == [ "." ]

      sources.map { |source| source.end_with?("/") ? "#{source}**" : source }
    end.flatten
  end

  it "builds the root Dockerfile from the repository context" do
    build_step = workflow.fetch("jobs").fetch("production-image").fetch("steps").find do |step|
      step.fetch("uses", "").start_with?("docker/build-push-action@")
    end

    expect(build_step.fetch("with")).to include("context" => ".", "file" => "./Dockerfile")
  end

  it "rebuilds the image when a file the Docker build copies changes" do
    paths = trigger.dig("pull_request", "paths")

    expect(context_sources).not_to be_empty
    expect(paths).to include("Dockerfile", ".github/workflows/production-image.yml")
    expect(paths).to include(*context_sources)
  end
end
