# frozen_string_literal: true

require "spec_helper"
require "active_support/all"
require_relative "../../../app/services/github_client"
require_relative "../../../scripts/lib/rspec_impact/results"
require_relative "../../../app/services/closeout_verifications/hosted_ci_contract"

RSpec.describe CloseoutVerifications::HostedCiContract, :no_db do
  let(:inputs) do
    { repository: "owner/repo", workflow_path: ".github/workflows/ci.yml", workflow_id: 123,
      definition_sha: "a" * 40, implementation_digest: "b" * 64 }
  end
  let(:client) { instance_double(GithubClient) }

  before do
    allow(client).to receive(:hosted_ci_implementation_sha256).and_return(GithubClient::IMPLEMENTATION_SHA256)
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
  it "refuses to fingerprint new files as though an older loaded verifier had adopted them" do
    described_class.implementation_digest
    stub_const("Paid::RspecImpact::RESULTS_IMPLEMENTATION_SHA256", "0" * 64)

    expect { described_class.implementation_digest }
      .to raise_error(described_class::Error, "hosted_proof_reload_required")
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
  it "binds the actual transport instance rather than a replacement global class" do
    stub_const("OldLoadedGithubClient", Class.new(GithubClient))
    stub_const("OldLoadedGithubClient::IMPLEMENTATION_SHA256", "0" * 64)

    expect { described_class.implementation_digest(client: OldLoadedGithubClient.allocate) }
      .to raise_error(described_class::Error, "hosted_proof_reload_required")
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
  it "resolves the reviewed target from a fresh authoritative head and its exact workflow blob" do
    expect(client).to receive(:default_branch_head).with("owner/repo", fresh: true)
      .and_return(branch: "main", sha: "c" * 40, repository_id: 17)
    expect(client).to receive(:workflow_definition).with("owner/repo", path: ".github/workflows/ci.yml", ref: "c" * 40)
      .and_return(workflow_id: 123, path: ".github/workflows/ci.yml", definition_sha: "a" * 40, source_sha: "c" * 40)

    target = described_class.resolve(client: client, repository: "owner/repo", workflow_path: ".github/workflows/ci.yml")
    expect(target).to eq(described_class.build(**inputs.merge(implementation_digest: described_class.implementation_digest)))
  end

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-003
  it "rejects a definition returned for another path or revision" do
    allow(client).to receive_messages(default_branch_head: { branch: "main", sha: "c" * 40, repository_id: 17 },
      workflow_definition: { workflow_id: 123, path: ".github/workflows/other.yml", definition_sha: "a" * 40, source_sha: "d" * 40 })

    expect { described_class.resolve(client: client, repository: "owner/repo", workflow_path: ".github/workflows/ci.yml") }
      .to raise_error(described_class::Error, "hosted_workflow_identity_invalid")
  end

  # @spec HOSTED-CI-EVIDENCE-003
  it "preserves a provider permission failure for the caller's unavailable outcome" do
    allow(client).to receive(:default_branch_head).and_raise(GithubClient::AuthenticationError)

    expect { described_class.resolve(client: client, repository: "owner/repo", workflow_path: ".github/workflows/ci.yml") }
      .to raise_error(GithubClient::AuthenticationError)
  end

  # @spec HOSTED-CI-EVIDENCE-001
  it "binds the reviewed workflow definition and provider identity in existing target fields" do
    target = described_class.build(**inputs)

    expect(target).to include(key: ".github/workflows/ci.yml", version: "paid_rspec_full_v1:123:#{'a' * 40}")
    expect(target.fetch(:digest)).to match(/\A[0-9a-f]{64}\z/)
    expect(described_class.build(**inputs)).to eq(target)
  end

  # @spec HOSTED-CI-EVIDENCE-001 @spec HOSTED-CI-EVIDENCE-007
  it "invalidates authority when repository, workflow, definition or proof implementation changes" do
    original = described_class.build(**inputs)
    changes = { repository: "other/repo", workflow_path: ".github/workflows/full.yml", workflow_id: 456,
      definition_sha: "c" * 40, implementation_digest: "d" * 64 }

    changes.each do |key, value|
      expect(described_class.build(**inputs.merge(key => value)).fetch(:digest)).not_to eq(original.fetch(:digest))
    end
  end

  # @spec HOSTED-CI-EVIDENCE-001
  it "normalizes repository case without changing the reviewed repository identity" do
    expect(described_class.build(**inputs.merge(repository: "OWNER/Repo"))).to eq(described_class.build(**inputs))
  end

  # @spec HOSTED-CI-EVIDENCE-001 @spec HOSTED-CI-EVIDENCE-004
  it "rejects noncanonical workflow paths and caller-supplied URLs" do
    %w[.github/workflows/../ci.yml .github/workflows/sub/ci.yml .github/workflows//ci.yml
       /.github/workflows/ci.yml https://example.com/ci.yml .github/workflows/ci.yml@main].each do |path|
      expect { described_class.build(**inputs.merge(workflow_path: path)) }
        .to raise_error(described_class::Error, "hosted_workflow_path_invalid")
    end
  end

  # @spec HOSTED-CI-EVIDENCE-001
  it "requires exact provider IDs and hash identities rather than coercing missing values" do
    [ nil, 0, -1, "123", 1.5 ].each do |id|
      expect { described_class.build(**inputs.merge(workflow_id: id)) }
        .to raise_error(described_class::Error, "hosted_workflow_identity_invalid")
    end
    [ :definition_sha, :implementation_digest ].each do |field|
      [ nil, "", "wrong", "../untrusted" ].each do |value|
        expect { described_class.build(**inputs.merge(field => value)) }
          .to raise_error(described_class::Error, "hosted_workflow_identity_invalid")
      end
    end
  end

  # @spec HOSTED-CI-EVIDENCE-001
  it "rejects an unqualified or URL-shaped repository" do
    [ "repo", "owner/repo/other", "https://github.com/owner/repo", "../repo", nil ].each do |repository|
      expect { described_class.build(**inputs.merge(repository: repository)) }
        .to raise_error(described_class::Error, "hosted_repository_invalid")
    end
  end
end
