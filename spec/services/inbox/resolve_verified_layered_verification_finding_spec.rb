# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Inbox::ResolveVerifiedLayeredVerificationFinding do
  # @spec LAYERED-VERIFY-033 OPERATOR-INBOX-029
  it "records revision-bound successful acceptance evidence without altering retained observations" do
    finding, result, user = finding_with_current_evidence
    retained_observations = finding.observations.deep_dup

    expect {
      resolve_verified_repair(finding:, user:, result_id: result.id, reason: "The scoped acceptance check now passes.")
    }.to change { finding.reload.status }.from("open").to("resolved")

    expect(finding.observations).to eq(retained_observations)
    expect(finding.decision.fetch("verified_repair_resolutions")).to contain_exactly(
      receipt_including(finding, user, reason: "The scoped acceptance check now passes.", check_result_ids: [ result.id ])
    )
  end

  # @spec LAYERED-VERIFY-033
  it "accepts whitespace-delimited evidence IDs without treating blanks as evidence" do
    finding, result, user = finding_with_current_evidence

    described_class.call(
      finding:, user:, code_revision: "b" * 40, source_revision: finding.obligation.external_revision,
      check_result_ids: [ "  #{result.id}" ], reason: "The scoped acceptance check now passes."
    )

    expect(finding.reload.decision.dig("verified_repair_resolutions", 0, "check_result_ids")).to eq([ result.id ])
  end

  # @spec LAYERED-VERIFY-033 LAYERED-VERIFY-017
  it "rejects a second resolution until a recurrence reopens the finding" do
    finding, first_result, user = finding_with_current_evidence
    resolve_verified_repair(finding:, user:, result_id: first_result.id, reason: "First verified repair.")
    second_result = current_result(finding, execution_state: "completed", obligation_coverage: "supported")

    expect {
      resolve_verified_repair(finding:, user:, result_id: second_result.id, reason: "Duplicate repair receipt.")
    }.to raise_error(described_class::InvalidEvidenceError, /not open/)

    expect(finding.reload.decision.fetch("verified_repair_resolutions").size).to eq(1)
  end

  # @spec LAYERED-VERIFY-033
  it "rejects acceptance evidence created before the first finding observation" do
    finding, stale_result, user = finding_with_current_evidence(result_before_observation: true)

    expect {
      resolve_verified_repair(finding:, user:, result_id: stale_result.id, reason: "Using evidence from before the discrepancy.")
    }.to raise_error(described_class::InvalidEvidenceError, /newer than the latest finding observation/)

    expect(finding.reload.status).to eq("open")
    expect(finding.decision).not_to have_key("verified_repair_resolutions")
  end

  # @spec LAYERED-VERIFY-033 LAYERED-VERIFY-017 OPERATOR-INBOX-029
  it "appends a recurrence resolution while retaining the earlier repair receipt" do
    finding, first_result, user = finding_with_current_evidence
    resolve_verified_repair(finding:, user:, result_id: first_result.id, reason: "First verified repair.")
    recurrence = current_result(finding, execution_state: "failed_assertion", obligation_coverage: "unresolved")
    finding.add_observation!(obligation: finding.obligation, agent_run: finding.agent_run, check_result_ids: [ recurrence.id ],
      evidence: { observed_behavior: { "check_results" => [ recurrence.id ] } })

    expect(finding.reload.status).to eq("open")

    second_result = current_result(finding, execution_state: "completed", obligation_coverage: "supported")
    resolve_verified_repair(finding:, user:, result_id: second_result.id, reason: "Second verified repair.")

    expect(finding.reload.status).to eq("resolved")
    expect(finding.decision.fetch("verified_repair_resolutions")).to match([
      receipt_including(finding, user, reason: "First verified repair.", check_result_ids: [ first_result.id ]),
      receipt_including(finding, user, reason: "Second verified repair.", check_result_ids: [ second_result.id ])
    ])
  end

  # @spec LAYERED-VERIFY-033 LAYERED-VERIFY-017
  it "rejects acceptance evidence already used before the latest recurrence" do
    finding, first_result, user = finding_with_current_evidence
    resolve_verified_repair(finding:, user:, result_id: first_result.id, reason: "First verified repair.")
    recurrence = current_result(finding, execution_state: "failed_assertion", obligation_coverage: "unresolved")
    finding.add_observation!(obligation: finding.obligation, agent_run: finding.agent_run, check_result_ids: [ recurrence.id ],
      evidence: { observed_behavior: { "check_results" => [ recurrence.id ] } })

    expect {
      resolve_verified_repair(finding:, user:, result_id: first_result.id, reason: "Reusing the first acceptance result.")
    }.to raise_error(described_class::InvalidEvidenceError, /newer than the latest finding observation/)

    expect(finding.reload.status).to eq("open")
    expect(finding.decision.fetch("verified_repair_resolutions").size).to eq(1)
  end

  # @spec LAYERED-VERIFY-033 LAYERED-VERIFY-017
  it "rejects unused acceptance evidence created before the latest recurrence" do
    finding, first_result, user = finding_with_current_evidence
    stale_result = current_result(finding, execution_state: "completed", obligation_coverage: "supported")
    resolve_verified_repair(finding:, user:, result_id: first_result.id, reason: "First verified repair.")
    recurrence = current_result(finding, execution_state: "failed_assertion", obligation_coverage: "unresolved")
    finding.add_observation!(obligation: finding.obligation, agent_run: finding.agent_run, check_result_ids: [ recurrence.id ],
      evidence: { observed_behavior: { "check_results" => [ recurrence.id ] } })

    expect {
      resolve_verified_repair(finding:, user:, result_id: stale_result.id, reason: "Using an old unused result.")
    }.to raise_error(described_class::InvalidEvidenceError, /newer than the latest finding observation/)

    expect(finding.reload.status).to eq("open")
  end

  # @spec LAYERED-VERIFY-033
  it "rejects stale code scope and preserves the open finding" do
    finding, result, user = finding_with_current_evidence

    expect {
      described_class.call(finding:, user:, code_revision: "a" * 40, source_revision: finding.obligation.external_revision,
        check_result_ids: [ result.id ], reason: "The scoped acceptance check now passes.")
    }.to raise_error(described_class::StaleRevisionError, /code revision changed/)

    expect(finding.reload.status).to eq("open")
  end

  # @spec LAYERED-VERIFY-033
  it "rejects a changed obligation source even when the code revision is current" do
    finding, result, user, github_client = finding_with_current_evidence
    allow(github_client).to receive(:file_content)
      .with(finding.project.full_name, path: "docs/intent/payments-specs.md", ref: "b" * 40).and_return("changed source")

    expect {
      described_class.call(finding:, user:, code_revision: "b" * 40, source_revision: finding.obligation.external_revision,
        check_result_ids: [ result.id ], reason: "The scoped acceptance check now passes.")
    }.to raise_error(described_class::StaleRevisionError, /obligation source changed/)

    expect(finding.reload.status).to eq("open")
  end

  # @spec LAYERED-VERIFY-033
  it "preserves failed or uncertain acceptance evidence instead of resolving" do
    finding, result, user = finding_with_current_evidence(execution_state: "incomplete", obligation_coverage: "unresolved")

    expect {
      described_class.call(finding:, user:, code_revision: "b" * 40, source_revision: finding.obligation.external_revision,
        check_result_ids: [ result.id ], reason: "The scoped acceptance check now passes.")
    }.to raise_error(described_class::InvalidEvidenceError, /completed, supported/)

    expect(finding.reload.status).to eq("open")
  end

  # @spec LAYERED-VERIFY-033
  it "rejects successful evidence for a different correspondence claim under the same obligation" do
    finding, _result, user = finding_with_current_evidence
    unrelated_claim = create(:layered_verification_correspondence_claim, obligation: finding.obligation,
      claim_type: finding.correspondence_claim_type)
    unrelated_result = current_result(finding, execution_state: "completed", obligation_coverage: "supported",
      correspondence_claim: unrelated_claim)

    expect {
      resolve_verified_repair(finding:, user:, result_id: unrelated_result.id,
        reason: "A different correspondence check passes.")
    }.to raise_error(described_class::InvalidEvidenceError, /latest discrepancy/)

    expect(finding.reload.status).to eq("open")
  end

  private

  def finding_with_current_evidence(execution_state: "completed", obligation_coverage: "supported",
    result_before_observation: false)
    account = create(:account)
    user = create(:user, :owner, account:)
    project = create(:project, account:, created_by: user)
    source = "PAYMENTS-017 requires one captured charge."
    obligation = create(:layered_verification_obligation, project:, canonical_source_path: "docs/intent/payments-specs.md",
      external_revision: Digest::SHA256.hexdigest(source))
    github_client = instance_double(GithubClient)
    allow(GithubClient).to receive(:new).and_return(github_client)
    allow(github_client).to receive(:ref).with(project.full_name, "heads/#{project.default_branch}")
      .and_return(OpenStruct.new(object: OpenStruct.new(sha: "b" * 40)))
    allow(github_client).to receive(:file_content).with(project.full_name, path: "docs/intent/payments-specs.md", ref: "b" * 40).and_return(source)
    audit = create(:agent_run, project:, goal: "layered_verification_audit")
    finding = create(:layered_verification_finding, project:, obligation:, agent_run: audit)
    correspondence_claim = create(:layered_verification_correspondence_claim, obligation:,
      claim_type: finding.correspondence_claim_type)
    result = current_result(finding, execution_state:, obligation_coverage:) if result_before_observation
    discrepancy = current_result(finding, execution_state: "failed_assertion", obligation_coverage: "contradicted",
      correspondence_claim:)
    finding.add_observation!(obligation:, agent_run: audit, check_result_ids: [ discrepancy.id ],
      evidence: { observed_behavior: { "check_results" => [ discrepancy.id ] } })
    result ||= current_result(finding, execution_state:, obligation_coverage:)
    [ finding, result, user, github_client ]
  end

  def current_result(finding, execution_state:, obligation_coverage:, correspondence_claim: nil)
    correspondence_claim ||= finding.obligation.correspondence_claims.first
    create(:layered_verification_check_result, obligation: finding.obligation, agent_run: finding.agent_run,
      correspondence_claim:, execution_state:, obligation_coverage:,
      cause_signature: ("verification-conflict" if obligation_coverage == "contradicted"),
      input_revision: { "code" => "b" * 40, "external_revision" => finding.obligation.external_revision })
  end

  def resolve_verified_repair(finding:, user:, result_id:, reason:)
    described_class.call(finding:, user:, code_revision: "b" * 40, source_revision: finding.obligation.external_revision,
      check_result_ids: [ result_id ], reason:)
  end

  def receipt_including(finding, user, reason:, check_result_ids:)
    including(
      "reason" => reason, "resolved_by_id" => user.id, "code_revision" => "b" * 40,
      "source_revision" => finding.obligation.external_revision, "check_result_ids" => check_result_ids
    )
  end
end
