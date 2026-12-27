# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Reviews::Verification::PostTrackedReview do
  let(:project) { create(:project) }
  let(:agent_run) do
    create(:agent_run, project: project, goal: "review",
      source_pull_request_number: 42, status: "running")
  end
  let(:bot_token) { "bot-installation-token" }
  let(:bot_client) { instance_double(GithubClient) }
  let(:created_review) do
    OpenStruct.new(
      id: 987_654, body: "A useful summary.", commit_id: "pinnedsha123", state: "COMMENTED",
      html_url: "https://github.com/#{project.full_name}/pull/42#pullrequestreview-987654"
    )
  end

  before do
    allow(Github::ReviewBotInstallationToken).to receive(:new).and_return(
      instance_double(Github::ReviewBotInstallationToken, fetch: bot_token)
    )
    allow(GithubClient).to receive(:new).with(token: bot_token).and_return(bot_client)
    allow(bot_client).to receive_messages(
      create_pull_request_review_payload: created_review,
      pull_request: OpenStruct.new(head: OpenStruct.new(sha: "pinnedsha123")),
      pull_request_review_comments: []
    )
  end

  describe ".call" do
    let(:review_comment) { { path: "app/foo.rb", line: 3, side: "RIGHT", body: "Fix this." } }

    # @spec REVIEW-VERIFY-006
    it "posts one COMMENT review under the review-bot token with the Paid marker and pinned commit" do
      allow(bot_client).to receive(:pull_request_review_comments).and_return([ { id: 81, body: "Fix this.", pull_request_review_id: 987_654 } ])
      result = described_class.call(
        agent_run: agent_run, body: "Found one issue.",
        comments: [ review_comment ], commit_sha: "pinnedsha123"
      )

      expect(bot_client).to have_received(:create_pull_request_review_payload).with(
        project.full_name, 42,
        {
          body: a_string_starting_with(Github::ReviewMarker::PAID_REVIEW_MARKER)
            .and(include("## Code Review", "Found one issue.")),
          event: "COMMENT",
          commit_id: "pinnedsha123",
          comments: [ review_comment ]
        }
      )
      expect(result[:review_id]).to eq(987_654)
      expect(result[:already_posted]).to be false

      agent_run.reload
      expect(agent_run.review_posted_at).to be_present
      expect(agent_run.review_url).to eq(created_review.html_url)
    end

    # @spec REVIEW-VERIFY-006
    it "does not post a second review when the run already posted one" do
      publication = Reviews::Publication::ReviewArtifact.provider_result(
        submission: Reviews::Publication::ReviewArtifact.submission(body: "A useful summary."),
        review: created_review.to_h, comments: [], current_head_sha: "pinnedsha123"
      )
      agent_run.update!(review_posted_at: 5.minutes.ago, review_url: created_review.html_url,
        review_proxy_diagnostics: { publication: publication.diagnostics })

      result = described_class.call(
        agent_run: agent_run, body: "again", comments: [], commit_sha: "sha"
      )

      expect(result[:already_posted]).to be true
      expect(result[:review_url]).to eq(created_review.html_url)
      expect(bot_client).not_to have_received(:create_pull_request_review_payload)
    end

    it "recovers from a pending-review 422 by deleting the pending review and retrying once" do
      pending_review = { id: 111, state: "PENDING", user_login: "paid-code-reviewer[bot]" }
      allow(bot_client).to receive_messages(pull_request_reviews: [ pending_review ], delete_pending_pull_request_review: true)
      create_calls = 0
      allow(bot_client).to receive(:create_pull_request_review_payload) do |*_args|
        create_calls += 1
        if create_calls == 1
          raise GithubClient::ApiError.new("Only one pending review per pull request is allowed", status: 422)
        end

        created_review
      end

      described_class.call(agent_run: agent_run, body: "body", comments: [], commit_sha: "sha")

      expect(bot_client).to have_received(:delete_pending_pull_request_review)
        .with(project.full_name, 42, 111)
      expect(bot_client).to have_received(:create_pull_request_review_payload).twice
      expect(agent_run.reload.review_posted_at).to be_present
    end

    it "does not swallow unrelated upstream errors" do
      allow(bot_client).to receive(:create_pull_request_review_payload)
        .and_raise(GithubClient::ApiError.new("Validation Failed", status: 422))

      expect {
        described_class.call(agent_run: agent_run, body: "body", comments: [], commit_sha: "sha")
      }.to raise_error(GithubClient::ApiError)

      expect(agent_run.reload.review_posted_at).to be_blank
    end

    context "with publication integrity checks" do
      let(:created_review) do
        OpenStruct.new(id: 987_654, html_url: "https://example.com/review/987654",
          body: "A useful summary.", commit_id: "pinnedsha123")
      end
      let(:provider_comments) do
        [ { id: 81, body: "Fix this.", pull_request_review_id: 987_654 } ]
      end

      before do
        allow(bot_client).to receive_messages(
          pull_request: OpenStruct.new(head: OpenStruct.new(sha: "pinnedsha123")),
          pull_request_review_comments: provider_comments
        )
      end

      # @spec REVIEW-PR-010
      it "rejects blank inline findings without submitting a review" do
        expect {
          described_class.call(agent_run:, body: "Summary", comments: [ review_comment.merge(body: " \n") ], commit_sha: "pinnedsha123")
        }.to raise_error(/Review publication is incomplete/)

        expect(bot_client).not_to have_received(:create_pull_request_review_payload)
      end

      # @spec REVIEW-PR-010
      it "does not record delivery when provider inline content is empty" do
        provider_comments.first[:body] = ""

        expect {
          described_class.call(agent_run:, body: "", comments: [ review_comment ], commit_sha: "pinnedsha123")
        }.to raise_error(/Review publication is incomplete/)

        expect(agent_run.reload.review_posted_at).to be_nil
      end

      # @spec REVIEW-PR-010
      it "does not record a summary whose provider commit is stale" do
        created_review.commit_id = "old-head"
        allow(bot_client).to receive(:pull_request_review_comments).and_return([])

        expect {
          described_class.call(agent_run:, body: "Summary", comments: [], commit_sha: "pinnedsha123")
        }.to raise_error(/Review publication is incomplete/)

        expect(agent_run.reload.review_posted_at).to be_nil
      end

      # @spec REVIEW-PR-010
      it "does not mistake failed provider lookup for delivered publication" do
        allow(bot_client).to receive(:pull_request_review_comments).and_raise(GithubClient::Error, "Unavailable")

        expect {
          described_class.call(agent_run:, body: "Summary", comments: [], commit_sha: "pinnedsha123")
        }.to raise_error(/Review publication is provider evidence unavailable/)

        expect(agent_run.reload.review_posted_at).to be_nil
      end

      # @spec REVIEW-PR-010
      it "does not submit again after an incomplete callback" do
        provider_comments.first[:body] = ""
        2.times do
          expect {
            described_class.call(agent_run:, body: "", comments: [ review_comment ], commit_sha: "pinnedsha123")
          }.to raise_error(/Review publication is incomplete/)
        end

        expect(bot_client).to have_received(:create_pull_request_review_payload).once
      end

      # @spec REVIEW-PR-010
      it "retains meaningful inline-only publication without a summary" do
        created_review.body = ""
        result = described_class.call(agent_run:, body: "", comments: [ review_comment ], commit_sha: "pinnedsha123")

        expect(result[:review_id]).to eq(987_654)
        expect(agent_run.reload.review_posted_at).to be_present
      end
    end
  end
end
