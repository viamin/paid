# frozen_string_literal: true

module Reviews
  module Publication
    # Verifies content after an authenticated POST or author-filtered recovery.
    # @spec REVIEW-PR-010
    class VerifyDelivery
      def self.call(client:, repo:, number:, review:, submission: nil)
        submitted = submission.present?
        review = review.to_h if review.respond_to?(:to_h) && !review.is_a?(Array)
        review = review.is_a?(Hash) ? review.stringify_keys : {}
        raise GithubClient::IncompleteReviewsError, "Review identity is unavailable" if review["id"].blank?

        comments = client.pull_request_review_comments(repo, number, review_id: review.fetch("id"))
        submission ||= ReviewArtifact.submission(
          body: review["body"], comments:, event: review["state"].to_s.casecmp("APPROVED").zero? ? "APPROVE" : "COMMENT"
        )
        pr = client.pull_request(repo, number)
        head = pr.respond_to?(:head) ? pr.head : nil
        current_head_sha = head.sha if head.respond_to?(:sha)
        result = ReviewArtifact.provider_result(submission:, review:, comments:, current_head_sha:)
        with_origin(result, submitted)
      rescue GithubClient::Error
        submission ||= ReviewArtifact.submission
        result = ReviewArtifact.provider_result(submission:, review:, comments: nil, current_head_sha: nil)
        with_origin(result, submitted)
      end

      def self.with_origin(result, submitted)
        return result if submitted

        diagnostics = result.diagnostics.except(:submitted_comment_count, :submitted_body_lengths, :submitted_summary_length, :submitted_event)
        result.with(diagnostics: diagnostics.merge(artifact_origin: "provider_reconciliation"))
      end
      private_class_method :with_origin
    end
  end
end
