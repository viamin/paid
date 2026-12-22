# frozen_string_literal: true

require "rails_helper"

# @spec DESIGN-RECONCILIATION-001
RSpec.describe FeatureIntents::AssessDesignArtifactCandidates do
  before do
    configure_llm_routing(project: project)
    allow(Rails).to receive(:cache).and_return(cache)
  end

  after { Current.user = nil }

  let(:project) { create(:project, owner: "acme", repo: "widget") }
  let(:artifact) { { path: "docs/rdrs/RDR-100.md", revision: "a" * 40, body: "Implement repository traceability." } }
  let(:issues) do
    [ { repository: "acme/widget", number: 10, state: "open", revision: "2026-10-16T00:00:00Z", title: "Traceability", body: "Implement traceability." } ]
  end

  let(:cache) { ActiveSupport::Cache::MemoryStore.new }


  it "retains a semantic match and reuses it for unchanged revisions" do
    response = instance_double(AgentHarness::Response, success?: true, output: '{"issue_identity":"acme/widget#10","explanation":"It implements the RDR scope."}')
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

    first = described_class.call(project:, artifact:, issues:)
    second = described_class.call(project:, artifact:, issues:)

    expect(first).to have_attributes(identity: "acme/widget#10", evidence: "It implements the RDR scope.")
    expect(second).to eq(first)
    expect(AgentHarness.conductor).to have_received(:execute_direct).once
  end

  it "retains a completed assessment after the former cache expiry" do
    response = instance_double(AgentHarness::Response, success?: true, output: '{"issue_identity":"acme/widget#10","explanation":"It implements the RDR scope."}')
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

    described_class.call(project:, artifact:, issues:)
    travel 8.days do
      described_class.call(project:, artifact:, issues:)
    end

    expect(AgentHarness.conductor).to have_received(:execute_direct).once
  end

  # @spec DESIGN-RECONCILIATION-001
  it "reassesses a typed no-match cached before response-shape validation" do
    legacy_key = [ "design-artifact-semantic-assessment", project.id, artifact[:path], artifact[:revision],
      Digest::SHA256.hexdigest("acme/widget#10#2026-10-16T00:00:00Z") ].join(":")
    cache.write(legacy_key, { "identity" => nil, "evidence" => "No semantic candidate covered the artifact", "complete" => true })
    response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":"acme/widget#10","explanation":"It implements the RDR scope."}')
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

    first = described_class.call(project:, artifact:, issues:)
    second = described_class.call(project:, artifact:, issues:)

    expect(first).to have_attributes(identity: "acme/widget#10", complete: true)
    expect(second).to eq(first)
    expect(AgentHarness.conductor).to have_received(:execute_direct).once
  end

  it "reassesses when the artifact revision changes" do
    first_response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":null,"explanation":"The first revision has no match."}')
    second_response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":"acme/widget#10","explanation":"The revised artifact is covered."}')
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(first_response, second_response)

    first = described_class.call(project:, artifact:, issues:)
    second = described_class.call(project:, artifact: artifact.merge(revision: "b" * 40), issues:)

    expect(first).not_to be_covered
    expect(first).to be_complete
    expect(second).to have_attributes(identity: "acme/widget#10", evidence: "The revised artifact is covered.")
    expect(AgentHarness.conductor).to have_received(:execute_direct).twice
  end

  it "does not use closed work as semantic implementation coverage" do
    closed_issues = issues.map { |issue| issue.merge(state: "closed") }

    result = described_class.call(project:, artifact:, issues: closed_issues)

    expect(result).not_to be_covered
  end

  it "assesses candidates beyond the first batch before reporting no coverage" do
    batched_issues = (1..51).map do |number|
      { repository: "acme/widget", number:, state: "open", revision: "revision-#{number}", title: "Issue #{number}", body: "Scope #{number}." }
    end
    no_match_response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":null,"explanation":"No match in this batch."}')
    match_response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":"acme/widget#51","explanation":"It implements the RDR scope."}')
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(no_match_response, match_response)

    result = described_class.call(project:, artifact:, issues: batched_issues)

    expect(result).to have_attributes(identity: "acme/widget#51", evidence: "It implements the RDR scope.")
    expect(AgentHarness.conductor).to have_received(:execute_direct).twice
  end

  it "retries a malformed semantic response instead of caching it" do
    malformed_response = instance_double(AgentHarness::Response, success?: true, output: "[]")
    completed_response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":"acme/widget#10","explanation":"It implements the RDR scope."}')
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(malformed_response, completed_response)

    invalid = described_class.call(project:, artifact:, issues:)
    retry_result = described_class.call(project:, artifact:, issues:)

    expect(invalid).to have_attributes(identity: nil, evidence: "Semantic assessment returned an invalid response")
    expect(invalid).not_to be_complete
    expect(retry_result).to have_attributes(identity: "acme/widget#10", evidence: "It implements the RDR scope.")
    expect(AgentHarness.conductor).to have_received(:execute_direct).twice
  end

  {
    "an empty object" => {},
    "a missing identity" => { "explanation" => "No match" },
    "a missing no-match explanation" => { "issue_identity" => nil },
    "a missing match explanation" => { "issue_identity" => "acme/widget#10" },
    "a boolean identity" => { "issue_identity" => false, "explanation" => "No match" },
    "a blank identity" => { "issue_identity" => "", "explanation" => "No match" },
    "a non-text explanation" => { "issue_identity" => nil, "explanation" => [] },
    "a blank explanation" => { "issue_identity" => nil, "explanation" => " " }
  }.each do |description, payload|
    # @spec DESIGN-RECONCILIATION-001
    it "retries #{description} without caching a coverage judgment" do
      invalid_response = instance_double(AgentHarness::Response, success?: true, output: JSON.generate(payload))
      repaired_response = instance_double(AgentHarness::Response, success?: true,
        output: '{"issue_identity":"acme/widget#10","explanation":"It implements the RDR scope."}')
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(invalid_response, repaired_response)

      invalid = described_class.call(project:, artifact:, issues:)
      repaired = described_class.call(project:, artifact:, issues:)

      expect(invalid).not_to be_complete
      expect(invalid).not_to be_covered
      expect(repaired).to have_attributes(identity: "acme/widget#10", complete: true)
      expect(AgentHarness.conductor).to have_received(:execute_direct).twice
    end
  end

  it "retries an unavailable semantic assessment instead of caching it" do
    response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":"acme/widget#10","explanation":"It implements the RDR scope."}')
    attempts = 0
    allow(AgentHarness.conductor).to receive(:execute_direct) do
      attempts += 1
      raise AgentHarness::Error, "provider timeout" if attempts == 1

      response
    end

    unavailable = described_class.call(project:, artifact:, issues:)
    retry_result = described_class.call(project:, artifact:, issues:)

    expect(unavailable).to have_attributes(identity: nil, evidence: "Semantic assessment was unavailable")
    expect(unavailable).not_to be_complete
    expect(retry_result).to have_attributes(identity: "acme/widget#10", evidence: "It implements the RDR scope.")
    expect(AgentHarness.conductor).to have_received(:execute_direct).twice
  end

  it "retries an incomplete semantic assessment instead of caching it" do
    incomplete_response = instance_double(AgentHarness::Response, success?: false)
    completed_response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":"acme/widget#10","explanation":"It implements the RDR scope."}')
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(incomplete_response, completed_response)

    incomplete = described_class.call(project:, artifact:, issues:)
    retry_result = described_class.call(project:, artifact:, issues:)

    expect(incomplete).to have_attributes(identity: nil, evidence: "Semantic assessment did not complete")
    expect(incomplete).not_to be_complete
    expect(retry_result).to have_attributes(identity: "acme/widget#10", evidence: "It implements the RDR scope.")
    expect(AgentHarness.conductor).to have_received(:execute_direct).twice
  end

  it "keeps a completed no-match distinct from unavailable semantic coverage" do
    response = instance_double(AgentHarness::Response, success?: true,
      output: '{"issue_identity":null,"explanation":"No candidate implements this revision."}')
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

    result = described_class.call(project:, artifact:, issues:)

    expect(result).to have_attributes(identity: nil, evidence: "No candidate implements this revision.")
    expect(result).to be_complete
    expect(AgentHarness.conductor).to have_received(:execute_direct).once
  end
end
