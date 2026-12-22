# frozen_string_literal: true

require "rails_helper"

RSpec.describe Reviews::Publication::ReviewArtifact do
  def review(body: "Summary", commit_id: "head-sha", id: 71)
    { "id" => id, "body" => body, "commit_id" => commit_id, "state" => "COMMENTED" }
  end

  def comment(body: "Guard the missing path.", id: 81, review_id: 71)
    { "id" => id, "body" => body, "pull_request_review_id" => review_id }
  end

  # @spec REVIEW-PR-010
  it "rejects empty and whitespace inline finding bodies before publication" do
    [ "", " \n\t " ].each do |body|
      result = described_class.submission(body: "Summary", comments: [ { "body" => body } ])

      expect(result.status).to eq(:incomplete)
      expect(result.diagnostics).to include(submitted_comment_count: 1, submitted_body_lengths: [ body.length ])
    end
  end

  # @spec REVIEW-PR-010
  it "classifies a marker-only non-clean review as incomplete" do
    result = described_class.submission(
      body: "<!-- paid:code-review -->\n## Code Review\n\n",
      comments: []
    )

    expect(result.status).to eq(:incomplete)
  end

  # @spec REVIEW-PR-010
  it "recognizes an explicit clean outcome without inferring it from absent text" do
    payload = { body: "Generated no new comments. <!-- paid-review-clean -->", comments: [] }
    result = described_class.provider_result(
      submission: described_class.submission(**payload), review: review(body: payload[:body]),
      comments: [], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:clean)
  end

  # @spec REVIEW-PR-010
  it "preserves meaningful inline-only findings without requiring a summary" do
    submission = described_class.submission(body: "", comments: [ { "body" => "Guard the missing path." } ])
    result = described_class.provider_result(
      submission:, review: review(body: ""), comments: [ comment ], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:contentful_findings)
    expect(result.diagnostics).to include(review_id: 71, provider_comment_ids: [ 81 ])
  end

  # @spec REVIEW-PR-010
  it "does not accept a stale review commit as delivered" do
    submission = described_class.submission(body: "", comments: [ { "body" => "Guard the missing path." } ])
    result = described_class.provider_result(
      submission:, review: review(commit_id: "stale-sha"), comments: [ comment ], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:incomplete)
    expect(result.diagnostics).to include(head_matches_review: false)
  end

  # @spec REVIEW-PR-010
  it "classifies unexpectedly empty provider comments as incomplete" do
    submission = described_class.submission(body: "", comments: [ { "body" => "Guard the missing path." } ])
    result = described_class.provider_result(
      submission:, review: review(body: ""), comments: [ comment(body: "") ], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:incomplete)
    expect(result.diagnostics).to include(provider_body_lengths: [ 0 ])
  end

  # @spec REVIEW-PR-010
  it "does not mistake unavailable provider evidence for a clean review" do
    submission = described_class.submission(body: "", comments: [ { "body" => "Guard the missing path." } ])
    result = described_class.provider_result(
      submission:, review: review(body: ""), comments: nil, current_head_sha: nil
    )

    expect(result.status).to eq(:provider_evidence_unavailable)
  end

  # @spec REVIEW-PR-010
  it "retains submitted counts and lengths beside provider diagnostics" do
    body = "Guard the missing path."
    submission = described_class.submission(body: "", comments: [ { "body" => body } ])
    result = described_class.provider_result(
      submission:, review: review(body: ""), comments: [ comment(body:) ], current_head_sha: "head-sha"
    )

    expect(result.diagnostics).to include(submitted_comment_count: 1, submitted_body_lengths: [ body.length ])
  end

  # @spec REVIEW-PR-010
  it "rejects an explicit clean review from a stale head" do
    body = "Generated no new comments. <!-- paid-review-clean -->"
    result = described_class.provider_result(
      submission: described_class.submission(body:, comments: []),
      review: review(body:, commit_id: "old-head"), comments: [], current_head_sha: "new-head"
    )

    expect(result.status).to eq(:incomplete)
  end

  # @spec REVIEW-PR-010
  it "rejects a summary review from a stale head" do
    result = described_class.provider_result(
      submission: described_class.submission(body: "A useful review summary.", comments: []),
      review: review(commit_id: "old-head"), comments: [], current_head_sha: "new-head"
    )

    expect(result.status).to eq(:incomplete)
  end

  # @spec REVIEW-PR-010
  it "classifies missing clean-review provider evidence as unavailable" do
    body = "Generated no new comments. <!-- paid-review-clean -->"
    result = described_class.provider_result(
      submission: described_class.submission(body:, comments: []),
      review: nil, comments: [], current_head_sha: nil
    )

    expect(result.status).to eq(:provider_evidence_unavailable)
  end

  # @spec REVIEW-PR-010
  it "classifies a non-array comments payload as incomplete without raising" do
    result = described_class.submission(body: "Summary", comments: "not-an-array")

    expect(result.status).to eq(:incomplete)
  end

  # @spec REVIEW-PR-010
  it "keeps missing clean-review comment evidence unavailable" do
    body = "Generated no new comments. <!-- paid-review-clean -->"
    result = described_class.provider_result(
      submission: described_class.submission(body:, comments: []),
      review: review(body:), comments: nil, current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:provider_evidence_unavailable)
  end

  # @spec REVIEW-PR-010
  it "rejects unexpected provider comments on a clean submission" do
    body = "Generated no new comments. <!-- paid-review-clean -->"
    result = described_class.provider_result(
      submission: described_class.submission(body:, comments: []),
      review: review(body:), comments: [ comment ], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:incomplete)
  end

  # @spec REVIEW-PR-010
  it "rejects a non-string provider summary body" do
    result = described_class.provider_result(
      submission: described_class.submission(body: "Useful summary", comments: []),
      review: review(body: [ "not a body" ]), comments: [], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:incomplete)
  end

  # @spec REVIEW-PR-010
  it "does not interpret a false provider summary as an absent optional summary" do
    submission = described_class.submission(body: "", comments: [ { "body" => "Finding" } ])
    result = described_class.provider_result(
      submission:, review: review(body: false), comments: [ comment ], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:incomplete)
  end

  # @spec REVIEW-PR-010
  it "rejects a non-string provider inline body" do
    submission = described_class.submission(body: "", comments: [ { "body" => "Finding" } ])
    result = described_class.provider_result(
      submission:, review: review(body: ""), comments: [ comment(body: 42) ], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:incomplete)
  end

  # @spec REVIEW-PR-010
  it "preserves an explicit approved outcome without an optional summary" do
    submission = described_class.submission(body: nil, comments: [], event: "APPROVE")
    result = described_class.provider_result(
      submission:, review: review(body: "").merge("state" => "APPROVED"),
      comments: [], current_head_sha: "head-sha"
    )

    expect(submission.status).to eq(:clean)
    expect(result.status).to eq(:clean)
  end

  # @spec REVIEW-PR-010
  it "does not treat a pending provider review as delivered" do
    result = described_class.provider_result(
      submission: described_class.submission(body: "Useful summary", comments: []),
      review: review.merge("state" => "PENDING"), comments: [], current_head_sha: "head-sha"
    )

    expect(result.status).to eq(:incomplete)
  end
end
