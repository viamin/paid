# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"
require "tmpdir"
require_relative "../../../scripts/lib/rspec_impact"
require_relative "../../../scripts/lib/rspec_impact/github"

RSpec.describe Paid::RspecImpact::Github do
  subject(:client) { described_class.new(repo: "viamin/paid", token: "fixture-token") }

  # @spec TEST-SUITE-055 TEST-SUITE-033
  it "indexes baseline artifacts with the repository name filter and complete pagination" do
    artifacts = [ { "id" => 9, "workflow_run" => { "id" => 100 } }, { "id" => 8, "workflow_run" => { "id" => 99 } } ]
    artifacts.each_with_index do |artifact, index|
      stub_request(:get, "https://api.github.com/repos/viamin/paid/actions/artifacts")
        .with(query: { "name" => "rspec-impact-baseline", "per_page" => "100", "page" => (index + 1).to_s })
        .to_return(body: JSON.generate("total_count" => 2, "artifacts" => [ artifact ]))
    end

    expect(client.baseline_artifacts).to eq(artifacts)
  end

  # @spec TEST-SUITE-033
  it "does not forward repository credentials to redirected artifact storage" do
    stub_request(:get, "https://api.github.com/repos/viamin/paid/actions/artifacts/9/zip")
      .with(headers: { "Authorization" => "Bearer fixture-token" })
      .to_return(status: 302, headers: { "Location" => "https://artifact.example.invalid/archive" })
    stub_request(:get, "https://artifact.example.invalid/archive").to_return(body: "zip-data")
    Dir.mktmpdir do |directory|
      path = File.join(directory, "archive.zip")
      client.download({ "id" => 9, "expired" => false, "size_in_bytes" => 8 }, path)
      expect(File.binread(path)).to eq("zip-data")
    end
    expect(WebMock).to have_requested(:get, "https://artifact.example.invalid/archive")
      .with { |request| !request.headers.key?("Authorization") }
  end

  # @spec TEST-SUITE-033
  it "bounds received bytes even when provider size metadata understates the payload" do
    stub_const("Paid::RspecImpact::LIMIT", 16)
    stub_request(:get, "https://api.github.com/repos/viamin/paid/actions/artifacts/9/zip").to_return(body: "x" * 17)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "archive.zip")
      expect { client.download({ "id" => 9, "expired" => false, "size_in_bytes" => 1 }, path) }
        .to raise_error(Paid::RspecImpact::Unavailable, "artifact_too_large")
      expect(File).not_to exist(path)
    end
  end

  # @spec TEST-SUITE-055 TEST-SUITE-033
  it "enforces the remaining search byte allowance on the received payload" do
    stub_request(:get, "https://api.github.com/repos/viamin/paid/actions/artifacts/9/zip").to_return(body: "x" * 9)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "archive.zip")
      expect { client.download({ "id" => 9, "expired" => false, "size_in_bytes" => 1 }, path, max_bytes: 8) }
        .to raise_error(Paid::RspecImpact::Unavailable, "artifact_too_large")
      expect(File).not_to exist(path)
    end
  end

  # @spec TEST-SUITE-032
  it "refuses incomplete API pagination" do
    stub_request(:get, "https://api.github.com/repos/viamin/paid/actions/runs")
      .with(query: { "head_sha" => "a" * 40, "event" => "push", "per_page" => "100", "page" => "1" })
      .to_return(body: JSON.generate("total_count" => 2, "workflow_runs" => [ { "id" => 1 } ]))
    stub_request(:get, "https://api.github.com/repos/viamin/paid/actions/runs")
      .with(query: { "head_sha" => "a" * 40, "event" => "push", "per_page" => "100", "page" => "2" })
      .to_return(body: JSON.generate("total_count" => 2, "workflow_runs" => []))
    expect { client.runs("a" * 40) }.to raise_error(Paid::RspecImpact::Unavailable, "github_incomplete")
  end

  # @spec TEST-SUITE-032
  it "discovers successful publisher runs without the provider's conclusion filter" do
    newest = { "id" => 3, "run_attempt" => 1, "status" => "completed", "conclusion" => "success" }
    stub_request(:get, "https://api.github.com/repos/viamin/paid/actions/workflows/test-impact-baseline.yml/runs")
      .with(query: { "event" => "workflow_run", "per_page" => "100", "page" => "1" })
      .to_return(body: JSON.generate("total_count" => 2,
        "workflow_runs" => [ newest, { "id" => 2, "run_attempt" => 1, "status" => "completed", "conclusion" => "skipped" } ]))
    expect(client.publishers).to eq([ newest ])
  end

  # @spec TEST-SUITE-033
  it "bounds redirect chains" do
    stub_request(:get, "https://api.github.com/repos/viamin/paid")
      .to_return(status: 302, headers: { "Location" => "https://api.github.com/repos/viamin/paid" })
    expect { client.repository }.to raise_error(Paid::RspecImpact::Unavailable, "github_unavailable")
  end
end
