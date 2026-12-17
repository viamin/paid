# frozen_string_literal: true

require "spec_helper"
require "active_support/all"
require "webmock/rspec"
require_relative "../../app/services/github_client"

RSpec.describe GithubClient, :no_db do
  let(:service) { described_class.allocate }
  let(:api) { instance_double(Octokit::Client) }
  let(:connection) { instance_double(Faraday::Connection) }
  let(:location) { "https://productionresultssa1.blob.core.windows.net/evidence/archive.zip?sig=fixture" }
  let(:deadline) { Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5 }

  before do
    allow(service).to receive_messages(client: api, actions_log_api_connection: connection,
      record_github_health_success: nil, record_github_health_failure: nil)
  end

  def artifact
    Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.com"),
      id: 42, name: "rspec-shard-0", size_in_bytes: 10, digest: "sha256:#{'a' * 64}", expired: false,
      workflow_run: { id: 51, head_sha: "b" * 40, repository_id: 17 })
  end

  def resource(**attributes)
    Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.com"), attributes)
  end

  # @spec HOSTED-CI-EVIDENCE-003
  it "reads a mutable run attempt without stale shared-cache evidence" do
    expect(api).to receive(:get).with("repos/owner/repo/actions/runs/51", headers: { "Cache-Control" => "no-cache" })
      .and_return(resource(id: 51, run_attempt: 2))

    expect(service.actions_run("owner/repo", 51, fresh: true).run_attempt).to eq(2)
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-003
  it "reads the authoritative default branch and head without shared GET-cache reuse" do
    expect(api).to receive(:get).with("repos/owner/repo", headers: { "Cache-Control" => "no-cache" })
      .and_return(resource(id: 17, full_name: "owner/repo", default_branch: "main"))
    expect(api).to receive(:get).with("repos/owner/repo/git/ref/heads/main", headers: { "Cache-Control" => "no-cache" })
      .and_return(resource(object: { sha: "c" * 40 }))

    expect(service.default_branch_head("owner/repo", fresh: true)).to eq(branch: "main", sha: "c" * 40, repository_id: 17)
  end

  # @spec HOSTED-CI-EVIDENCE-001
  it "resolves workflow identity against a regular Git blob at the exact revision" do
    expect(api).to receive(:get).with("repos/owner/repo/actions/workflows/ci.yml", headers: { "Cache-Control" => "no-cache" })
      .and_return(resource(id: 123, path: ".github/workflows/ci.yml", state: "active"))
    expect(api).to receive(:tree).with("owner/repo", "c" * 40, recursive: true)
      .and_return(resource(truncated: false, tree: [ { path: ".github/workflows/ci.yml", mode: "100644", type: "blob", sha: "a" * 40 } ]))

    expect(service.workflow_definition("owner/repo", path: ".github/workflows/ci.yml", ref: "c" * 40))
      .to eq(workflow_id: 123, path: ".github/workflows/ci.yml", definition_sha: "a" * 40, source_sha: "c" * 40)
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-004
  it "refuses invalid workflow paths before making a provider request" do
    expect(api).not_to receive(:get)

    expect { service.workflow_definition("owner/repo", path: ".github/workflows/../ci.yml", ref: "c" * 40) }
      .to raise_error(described_class::Error, /workflow path/)
  end

  # @spec HOSTED-CI-EVIDENCE-001
  it "rejects symlink definitions rather than dereferencing a different file" do
    allow(api).to receive_messages(get: resource(id: 123, path: ".github/workflows/ci.yml", state: "active"),
      tree: resource(truncated: false,
        tree: [ { path: ".github/workflows/ci.yml", mode: "120000", type: "blob", sha: "a" * 40 } ]))

    expect { service.workflow_definition("owner/repo", path: ".github/workflows/ci.yml", ref: "c" * 40) }
      .to raise_error(described_class::Error, /unavailable/)
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-003
  it "rejects truncated definition trees even when the requested file is present" do
    allow(api).to receive_messages(get: resource(id: 123, path: ".github/workflows/ci.yml", state: "active"),
      tree: resource(truncated: true,
        tree: [ { path: ".github/workflows/ci.yml", mode: "100644", type: "blob", sha: "a" * 40 } ]))

    expect { service.workflow_definition("owner/repo", path: ".github/workflows/ci.yml", ref: "c" * 40) }
      .to raise_error(described_class::Error, /truncated/)
  end

  # @spec HOSTED-CI-EVIDENCE-003
  it "reads run-bound artifact identities without returning archive or signed URLs" do
    allow(api).to receive(:get).with("repos/owner/repo/actions/runs/51/artifacts",
      per_page: 100, headers: { "Cache-Control" => "no-cache" })
      .and_return(double(total_count: 1, artifacts: [ artifact ]))

    expect(service.workflow_run_artifacts("owner/repo", run_id: 51)).to eq([
      { id: 42, name: "rspec-shard-0", size_in_bytes: 10, digest: "sha256:#{'a' * 64}", expired: false,
        workflow_run: { id: 51, head_sha: "b" * 40, repository_id: 17 } }
    ])
  end

  # @spec HOSTED-CI-EVIDENCE-003
  it "rejects truncated artifact enumeration instead of using a partial list" do
    allow(api).to receive(:get).and_return(double(total_count: 101, artifacts: [ artifact ]))

    expect { service.workflow_run_artifacts("owner/repo", run_id: 51) }
      .to raise_error(described_class::Error, /truncated/)
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "downloads the approved signed hop without forwarding API authorization" do
    allow(connection).to receive(:get).with("repos/owner/repo/actions/artifacts/42/zip")
      .and_return(Faraday::Response.new(status: 302, response_headers: { "location" => location }))
    download = stub_request(:get, location).with { |request| !request.headers.key?("Authorization") }
      .to_return(status: 200, body: "ZIP fixture")

    expect(service.workflow_artifact_archive("owner/repo", artifact_id: 42, deadline: deadline)).to eq("ZIP fixture")
    expect(download).to have_been_requested.once
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "admits a GitHub-owned artifact download host instead of only the storage backend" do
    object_location = "https://objects.githubusercontent.com/evidence/archive.zip?sig=fixture"
    allow(connection).to receive(:get).with("repos/owner/repo/actions/artifacts/42/zip")
      .and_return(Faraday::Response.new(status: 302, response_headers: { "location" => object_location }))
    download = stub_request(:get, object_location).with { |request| !request.headers.key?("Authorization") }
      .to_return(status: 200, body: "ZIP fixture")

    expect(service.workflow_artifact_archive("owner/repo", artifact_id: 42, deadline: deadline)).to eq("ZIP fixture")
    expect(download).to have_been_requested.once
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects an unapproved redirect without requesting it or exposing its signature" do
    allow(connection).to receive(:get).and_return(Faraday::Response.new(status: 302,
      response_headers: { "location" => "https://attacker.example/archive?sig=private" }))

    expect { service.workflow_artifact_archive("owner/repo", artifact_id: 42, deadline: deadline) }
      .to raise_error(described_class::RedirectNotApprovedError) { |error|
        expect(error.message).not_to include("private")
        expect(error.resource).to eq(:artifact)
      }
    expect(a_request(:get, /attacker\.example/)).not_to have_been_made
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "keeps the job-log boundary fail-closed for hosts admitted only for artifacts" do
    allow(connection).to receive(:get).and_return(Faraday::Response.new(status: 302,
      response_headers: { "location" => "https://objects.githubusercontent.com/logs/789?sig=private" }))

    expect { service.check_run_log("owner/repo", job_id: 42) }
      .to raise_error(described_class::RedirectNotApprovedError) { |error| expect(error.resource).to eq(:job_log) }
    expect(a_request(:get, /objects\.githubusercontent\.com/)).not_to have_been_made
  end

  # @spec HOSTED-CI-EVIDENCE-003
  it "preserves authentication failure instead of claiming missing evidence" do
    allow(connection).to receive(:get).and_return(Faraday::Response.new(status: 401, response_headers: {}))

    expect { service.workflow_artifact_archive("owner/repo", artifact_id: 42, deadline: deadline) }
      .to raise_error(described_class::AuthenticationError)
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects oversized downloads before retaining their body" do
    allow(connection).to receive(:get).and_return(Faraday::Response.new(status: 302, response_headers: { "location" => location }))
    stub_request(:get, location).to_return(status: 200, body: "short", headers: { "Content-Length" => (33 * 1024 * 1024).to_s })

    expect { service.workflow_artifact_archive("owner/repo", artifact_id: 42, deadline: deadline) }
      .to raise_error(described_class::ApiError, /size limit/)
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "refuses to start a read after the shared deadline" do
    expect(connection).not_to receive(:get)

    expect { service.workflow_artifact_archive("owner/repo", artifact_id: 42, deadline: 0) }
      .to raise_error(described_class::ApiError, /deadline/)
  end

  # @spec HOSTED-CI-EVIDENCE-004 @spec GITHUB-SYNC-021
  it "preserves the smaller job-log bound while permitting a larger bounded artifact" do
    allow(connection).to receive(:get).and_return(Faraday::Response.new(status: 302, response_headers: { "location" => location }))
    body = "x" * (6 * 1024 * 1024)
    stub_request(:get, location).to_return(status: 200, body: body, headers: { "Content-Length" => body.bytesize.to_s })

    expect(service.workflow_artifact_archive("owner/repo", artifact_id: 42, deadline: deadline).bytesize).to eq(body.bytesize)
    expect { service.check_run_log("owner/repo", job_id: 42) }
      .to raise_error(described_class::ApiError, /size limit/)
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "bounds streamed bytes when the server omits Content-Length" do
    stub_const("GithubClient::MAX_ACTIONS_ARTIFACT_BYTES", 8)
    allow(connection).to receive(:get).and_return(Faraday::Response.new(status: 302, response_headers: { "location" => location }))
    stub_request(:get, location).to_return(status: 200, body: "123456789")

    expect { service.workflow_artifact_archive("owner/repo", artifact_id: 42, deadline: deadline) }
      .to raise_error(described_class::ApiError, /size limit/)
  end
end
