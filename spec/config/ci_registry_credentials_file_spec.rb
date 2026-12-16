# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "psych"

class CiRegistryCredentialsFile < Pathname
end

RSpec.describe CiRegistryCredentialsFile, :no_db do
  let(:repository_root) { Pathname.new(File.expand_path("../..", __dir__)) }

  # @spec TEST-SUITE-003
  it "uses the configured pull-only credential pair for every Docker Hub service" do
    expect(hub_services).not_to be_empty
    hub_services.each do |entry|
      aggregate_failures(entry.fetch(:name)) do
        expect(entry.fetch(:service).fetch("credentials", {})).to eq(
          "username" => "${{ secrets.DOCKERHUB_USERNAME }}",
          "password" => "${{ secrets.DOCKERHUB_TOKEN }}"
        )
      end
    end
  end

  # @spec TEST-SUITE-003
  it "keeps registry credential references out of job, step and service environments" do
    hub_services.each do |entry|
      environments = [ entry.fetch(:job)["env"], entry.fetch(:service)["env"] ]
      environments.concat(entry.fetch(:job).fetch("steps", []).map { |step| step["env"] })
      values = environments.compact.flat_map(&:values).join("\n")

      expect(values).not_to include("secrets.DOCKERHUB_")
    end
  end

  def hub_services
    repository_root.glob(".github/workflows/*.{yml,yaml}").flat_map do |path|
      workflow = Psych.safe_load_file(path, aliases: true)
      workflow.fetch("jobs", {}).flat_map do |job_name, job|
        Hash(job["services"]).filter_map do |service_name, service|
          next unless docker_hub?(service.fetch("image"))

          { name: "#{path.basename}/#{job_name}/#{service_name}", job:, service: }
        end
      end
    end
  end

  def docker_hub?(image)
    registry = image.split("/").first
    return true unless image.include?("/")
    return true if %w[docker.io registry-1.docker.io].include?(registry)

    !registry.match?(/[.:]/) && registry != "localhost"
  end
end
