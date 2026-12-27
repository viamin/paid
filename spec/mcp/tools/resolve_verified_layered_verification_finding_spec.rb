# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Tools::ResolveVerifiedLayeredVerificationFinding do
  before do
    allow(FeatureFlags).to receive(:enabled?).and_call_original
    allow(FeatureFlags).to receive(:enabled?).with(:layered_verification_add_on, project: kind_of(Project)).and_return(true)
  end

  # @spec LAYERED-VERIFY-033 OPERATOR-INBOX-029
  it "uses the shared confirmed resolution command and enforces project authorization" do
    account = create(:account)
    owner = create(:user, :owner, account:)
    project = create(:project, account:, created_by: owner)
    finding, result = current_finding(project:)

    expect {
      response = described_class.new(user: owner, session: nil).dispatch(
        project_id: project.id, finding_id: finding.id, code_revision: "b" * 40,
        source_revision: finding.obligation.external_revision, check_result_ids: [ result.id ],
        reason: "The scoped acceptance check now passes.", confirmed: true
      )

      expect(response).to include(finding_id: finding.id, status: "resolved")
    }.to change { finding.reload.status }.from("open").to("resolved")

    other = create(:user, :owner, account: create(:account))
    expect {
      described_class.new(user: other, session: nil).dispatch(
        project_id: project.id, finding_id: finding.id, code_revision: "b" * 40,
        source_revision: finding.obligation.external_revision, check_result_ids: [ result.id ],
        reason: "The scoped acceptance check now passes.", confirmed: true
      )
    }.to raise_error(ActiveRecord::RecordNotFound)
  end

  # @spec LAYERED-VERIFY-012
  it "is unavailable and refuses dispatch when layered verification is disabled" do
    account = create(:account)
    owner = create(:user, :owner, account:)
    project = create(:project, account:, created_by: owner)
    finding, result = current_finding(project:)
    allow(FeatureFlags).to receive(:enabled?).with(:layered_verification_add_on, project:).and_return(false)

    expect(described_class.available_to?(user: owner)).to be(false)
    expect(described_class.available_for_chat?(user: owner, session: build(:chat_session, project:))).to be(false)
    expect {
      described_class.new(user: owner, session: nil).dispatch(
        project_id: project.id, finding_id: finding.id, code_revision: "b" * 40,
        source_revision: finding.obligation.external_revision, check_result_ids: [ result.id ],
        reason: "The scoped acceptance check now passes.", confirmed: true
      )
    }.to raise_error(ArgumentError, /not enabled/)
    expect(finding.reload.status).to eq("open")
  end

  # @spec LAYERED-VERIFY-033
  it "converts stale revision and invalid evidence failures into client-visible argument errors" do
    owner = create(:user, :owner, account: create(:account))
    project = create(:project, account: owner.account, created_by: owner)
    finding, result = current_finding(project:)

    expect {
      described_class.new(user: owner, session: nil).dispatch(
        project_id: project.id, finding_id: finding.id, code_revision: "a" * 40,
        source_revision: finding.obligation.external_revision, check_result_ids: [ result.id ],
        reason: "The scoped acceptance check now passes.", confirmed: true
      )
    }.to raise_error(ArgumentError, /code revision changed/)

    incomplete_result = create(:layered_verification_check_result, obligation: finding.obligation,
      agent_run: finding.agent_run, execution_state: "incomplete", obligation_coverage: "supported",
      input_revision: { "code" => "b" * 40, "external_revision" => finding.obligation.external_revision })
    expect {
      described_class.new(user: owner, session: nil).dispatch(
        project_id: project.id, finding_id: finding.id, code_revision: "b" * 40,
        source_revision: finding.obligation.external_revision, check_result_ids: [ incomplete_result.id ],
        reason: "The scoped acceptance check now passes.", confirmed: true
      )
    }.to raise_error(ArgumentError, /completed, supported/)
  end

  private

  def current_finding(project:)
    source = "PAYMENTS-017 requires one captured charge."
    obligation = create(:layered_verification_obligation, project:, canonical_source_path: "docs/intent/payments-specs.md",
      external_revision: Digest::SHA256.hexdigest(source))
    client = instance_double(GithubClient)
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive(:ref).with(project.full_name, "heads/#{project.default_branch}")
      .and_return(OpenStruct.new(object: OpenStruct.new(sha: "b" * 40)))
    allow(client).to receive(:file_content).with(project.full_name, path: "docs/intent/payments-specs.md", ref: "b" * 40).and_return(source)
    audit = create(:agent_run, project:, goal: "layered_verification_audit")
    finding = create(:layered_verification_finding, project:, obligation:, agent_run: audit)
    discrepancy = create(:layered_verification_check_result, obligation:, agent_run: audit,
      execution_state: "failed_assertion", obligation_coverage: "contradicted", cause_signature: finding.cause_signature)
    finding.add_observation!(obligation:, agent_run: audit, check_result_ids: [ discrepancy.id ],
      evidence: { observed_behavior: { "check_results" => [ discrepancy.id ] } })
    result = create(:layered_verification_check_result, obligation:, agent_run: audit, execution_state: "completed",
      obligation_coverage: "supported", input_revision: { "code" => "b" * 40, "external_revision" => obligation.external_revision })
    [ finding, result ]
  end
end
