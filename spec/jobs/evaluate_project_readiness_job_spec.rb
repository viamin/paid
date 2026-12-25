# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

RSpec.describe EvaluateProjectReadinessJob do
  include ActiveJob::TestHelper

  let(:project) { create(:project, tdd_mode: "strict", primary_language: nil, repo_profile: {}) }
  let(:commit_sha) { "a" * 40 }
  let(:worktree_service) { instance_double(WorktreeService) }
  let(:elixir_checkout) do
    {
      directories: %w[.github/workflows test],
      files: {
        "mix.exs" => "defmodule Demo.MixProject do\nend\n",
        ".github/workflows/test.yml" => "name: test\n"
      }
    }
  end

  before do
    allow(WorktreeService).to receive(:new).with(project).and_return(worktree_service)
    allow(worktree_service).to receive(:ensure_cloned)
    allow(worktree_service).to receive(:current_commit_sha).and_return(commit_sha)
  end

  def evaluate_checkout(files:, directories: [])
    Dir.mktmpdir do |checkout_path|
      directories.each { |directory| FileUtils.mkdir_p(File.join(checkout_path, directory)) }
      files.each do |path, contents|
        destination = File.join(checkout_path, path)
        FileUtils.mkdir_p(File.dirname(destination))
        File.write(destination, contents)
      end
      allow(worktree_service).to receive(:with_temporary_checkout).with(commit_sha).and_yield(checkout_path)

      described_class.new.perform(project.id)
    end
  end

  it "imports an Elixir profile before recording readiness gaps" do # @spec PROJECT-READINESS-014 # @spec POLYGLOT-TEST-013
    project.update!(readiness_gaps: [ {
      "kind" => "missing_test_directory", "description" => "stale", "evidence" => { "ecosystem" => nil, "checked_paths" => [] }
    } ])

    evaluate_checkout(
      directories: [ ".github/workflows", "test" ],
      files: { "mix.exs" => "defmodule Demo.MixProject do\nend\n", ".github/workflows/test.yml" => "name: test\n" }
    )

    expect(project.reload.repo_profile).to include("languages" => [ "elixir" ])
    expect(project.readiness_gaps).to be_empty
  end

  it "imports Ruby and JavaScript before recording readiness gaps" do # @spec PROJECT-READINESS-014 # @spec POLYGLOT-TEST-013
    evaluate_checkout(
      directories: [ ".github/workflows", "spec" ],
      files: {
        "Gemfile" => "source 'https://rubygems.org'\n",
        "package.json" => JSON.dump({ "scripts" => { "test" => "jest" } }),
        ".github/workflows/test.yml" => "name: test\n"
      }
    )

    expect(project.reload.repo_profile).to include("languages" => %w[ruby javascript])
    expect(project.readiness_gaps).to be_empty
  end

  it "does not enqueue another evaluation when only profile scan metadata refreshes" do # @spec PROJECT-READINESS-014
    travel_to(Time.utc(2026, 11, 1, 12, 0, 0)) { evaluate_checkout(**elixir_checkout) }
    clear_enqueued_jobs

    travel_to(Time.utc(2026, 11, 2, 12, 0, 0)) do
      expect { evaluate_checkout(**elixir_checkout) }
        .not_to have_enqueued_job(described_class)
    end
  end

  it "enqueues one re-evaluation when the refreshed profile changes semantically" do # @spec PROJECT-READINESS-014
    travel_to(Time.utc(2026, 11, 1, 12, 0, 0)) { evaluate_checkout(**elixir_checkout) }
    clear_enqueued_jobs

    checkout = elixir_checkout.merge(files: elixir_checkout[:files].merge("Gemfile" => "source 'https://rubygems.org'\n"))
    travel_to(Time.utc(2026, 11, 2, 12, 0, 0)) do
      expect { evaluate_checkout(**checkout) }
        .to have_enqueued_job(described_class).with(project.id)
    end
  end

  it "does not replace a prior snapshot when the checkout is unavailable" do # @spec PROJECT-READINESS-014
    project.update!(readiness_gaps: [ { "kind" => "missing_ci", "description" => "stale", "evidence" => {} } ])
    allow(worktree_service).to receive(:with_temporary_checkout).with(commit_sha)
      .and_raise(WorktreeService::Error, "checkout unavailable")

    expect { described_class.new.perform(project.id) }.to raise_error(WorktreeService::Error, "checkout unavailable")
    expect(project.reload.readiness_gaps).to eq([ { "kind" => "missing_ci", "description" => "stale", "evidence" => {} } ])
  end
end
