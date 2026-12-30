# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::DependencyFulfillment do
  let(:project) { create(:project) }
  let(:dependent) { create(:issue, project:) }
  let(:target) { create(:issue, project:) }
  let(:dependency) { create(:issue_dependency, issue: dependent, depends_on_issue: target, declaration_milestone: milestone) }
  let(:milestone) { "implementation" }

  def merged_pr(evidence: "agent_run", commit: "a" * 40)
    pr = create(:issue, :pull_request, project:, body: "Implementation scope: API surface consumed API",
      github_state: "closed", pr_review_phase: "merged",
      merged_commit_sha: commit, github_html_url: "https://github.com/#{project.owner}/#{project.repo}/pull/42")
    create(:pull_request_implementation_link, pull_request: pr, issue: target, evidence:)
    pr
  end

  # @spec DEPENDENCY-DECLARATIONS-015
  it "releases implementation prerequisites only with trusted linked merged revision evidence" do
    merged_pr

    expect(target.implemented_by_links.reload.sole.pull_request).to have_attributes(
      github_state: "closed", pr_review_phase: "merged", merged_commit_sha: "a" * 40
    )

    expect(described_class.call(dependency:)).to be(true)
  end

  # @spec DEPENDENCY-DECLARATIONS-015
  it "does not release an implementation prerequisite for a partial or report-only PR" do
    merged_pr(evidence: "closing_reference")

    expect(described_class.call(dependency:)).to be(false)
  end

  # @spec DEPENDENCY-DECLARATIONS-015
  it "does not release implementation evidence without an immutable merge revision" do
    merged_pr(commit: nil)

    expect(described_class.call(dependency:)).to be(false)
  end

  # @spec DEPENDENCY-DECLARATIONS-015
  it "does not reuse evidence when the declared scope changes" do
    merged_pr
    dependency.update!(declaration_scope: "different scope")

    expect(described_class.call(dependency:)).to be(false)
  end

  # @spec DEPENDENCY-DECLARATIONS-015
  it "keeps acceptance and deployment decisions independent" do
    target.update!(github_state: "closed", pr_review_phase: "merged")
    acceptance = create(:issue_dependency, issue: dependent, depends_on_issue: target, declaration_milestone: "acceptance")
    deployment_dependent = create(:issue, project:)
    deployment = create(:issue_dependency, issue: deployment_dependent, depends_on_issue: target, declaration_milestone: "deployment",
      requires_deployment: true)

    expect(described_class.call(dependency: acceptance)).to be(true)
    expect(described_class.call(dependency: deployment)).to be(false)
  end
end
