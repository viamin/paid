# frozen_string_literal: true

require "rails_helper"

RSpec.describe GithubClient do
  let(:client) { described_class.new(token: "review-token") }
  let(:comments_url) { "https://api.github.com/repos/example/repo/pulls/42/reviews/71/comments" }

  def provider_comment(id)
    { id:, body: "Finding #{id}.", user: { login: "paid-code-reviewer" },
      pull_request_review_id: 71, created_at: "2026-12-01T00:00:00Z", path: "app/example.rb" }
  end

  def stub_page(page, comments, next_page: nil)
    headers = { "Content-Type" => "application/json" }
    headers["Link"] = %(<#{comments_url}?per_page=100&page=#{next_page}>; rel="next") if next_page
    stub_request(:get, "#{comments_url}?per_page=100&page=#{page}")
      .to_return(status: 200, body: comments.to_json, headers:)
  end

  # @spec REVIEW-PR-010
  it "loads comments for the exact review instead of the whole pull request" do
    stub_page(1, [ provider_comment(81) ])

    result = client.pull_request_review_comments("example/repo", 42, review_id: 71)

    expect(result).to contain_exactly(include(id: 81, body: "Finding 81.", pull_request_review_id: 71))
    expect(WebMock).not_to have_requested(:get, "https://api.github.com/repos/example/repo/pulls/42/comments")
  end

  # @spec REVIEW-PR-010
  it "follows the provider next-page indicator before accepting the listing" do
    stub_page(1, [ provider_comment(81) ], next_page: 2)
    stub_page(2, [ provider_comment(82) ])

    result = client.pull_request_review_comments("example/repo", 42, review_id: 71)

    expect(result.pluck(:id)).to eq([ 81, 82 ])
  end

  # @spec REVIEW-PR-010
  it "rejects an incomplete listing when the page budget is exhausted" do
    10.times { |index| stub_page(index + 1, [ provider_comment(index + 1) ], next_page: index + 2) }

    expect {
      client.pull_request_review_comments("example/repo", 42, review_id: 71)
    }.to raise_error(described_class::IncompleteReviewsError)

    expect(WebMock).not_to have_requested(:get, "#{comments_url}?per_page=100&page=11")
  end

  # @spec REVIEW-PR-010
  it "does not return the first page when a later provider page fails" do
    stub_page(1, [ provider_comment(81) ], next_page: 2)
    stub_request(:get, "#{comments_url}?per_page=100&page=2")
      .to_return(status: 503, body: { message: "Unavailable" }.to_json,
                 headers: { "Content-Type" => "application/json" })

    expect {
      client.pull_request_review_comments("example/repo", 42, review_id: 71)
    }.to raise_error(described_class::Error)
  end

  # @spec REVIEW-PR-010
  it "rejects evidence above the existing review-byte budget" do
    stub_const("GithubClient::REVIEW_THREAD_MAX_BYTES", 32)
    stub_page(1, [ provider_comment(81).merge(body: "x" * 64) ])

    expect {
      client.pull_request_review_comments("example/repo", 42, review_id: 71)
    }.to raise_error(described_class::IncompleteReviewsError)
  end

  # @spec REVIEW-PR-010
  it "does not interpret a malformed provider page as an empty comment set" do
    stub_page(1, { message: "Not a list" })

    expect {
      client.pull_request_review_comments("example/repo", 42, review_id: 71)
    }.to raise_error(described_class::IncompleteReviewsError)
  end

  # @spec REVIEW-PR-010
  it "refuses an invalid review identity without a provider request" do
    expect {
      client.pull_request_review_comments("example/repo", 42, review_id: "71/other")
    }.to raise_error(described_class::IncompleteReviewsError)

    expect(WebMock).not_to have_requested(:get, %r{\Ahttps://api\.github\.com/})
  end
end
