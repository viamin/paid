# frozen_string_literal: true

module Reviews
  module Verification
    # Posts the final verified review through the tracked path (#3898): the
    # paid-code-reviewer GitHub App installation-token identity, the shared
    # Paid review marker, event COMMENT, and the pinned head SHA — the same
    # contract the containerized reviewer's proxy posts, so
    # CompleteReviewGoalActivity recognizes either pipeline's review.
    #
    # Idempotent per agent run: once a run has +review_posted_at+ set, later
    # calls return the recorded review instead of posting a second one. A
    # pending-review 422 (a previous interrupted post left a PENDING review)
    # is recovered by deleting the bot's pending review and retrying exactly
    # once; any other upstream error propagates.
    #
    # @spec REVIEW-VERIFY-006
    class PostTrackedReview
      PENDING_REVIEW_ERROR_PATTERN = /one pending review per pull request/i
      COMMENT_KEYS = %i[path line side body].freeze

      # @param agent_run [AgentRun] the review-goal run
      # @param body [String] review body without the marker prefix
      # @param comments [Array<Hash>] :path, :line, :side, :body entries
      # @param commit_sha [String] pinned PR head SHA
      # @return [Hash] :review_id, :review_url, :already_posted
      def self.call(agent_run:, body:, comments:, commit_sha:)
        new(agent_run:, body:, comments:, commit_sha:).call
      end

      def initialize(agent_run:, body:, comments:, commit_sha:)
        @agent_run = agent_run
        @body = body
        @comments = comments || []
        @commit_sha = commit_sha
      end

      def call
        reject_previous_failure!
        if @agent_run.review_posted_at.present?
          verify_existing_review! unless @agent_run.finished? || verified_receipt?
          return already_posted_result
        end
        raise Publication::ReviewArtifact::Error, :provider_evidence_unavailable if @agent_run.finished?

        submission = Publication::ReviewArtifact.submission(body: @body, comments: @comments, event: "COMMENT")
        record_and_require_delivery!(submission) unless submission.delivered?

        review = create_review
        publication = Publication::VerifyDelivery.call(
          client: bot_client, repo: repo_full_name, number: pr_number, review:,
          submission:
        )
        record_and_require_delivery!(publication, forwarded_summary_length: review_payload[:body].length)
        @agent_run.update!(review_posted_at: Time.current, review_url: review.html_url)
        { review_id: review.id, review_url: review.html_url, already_posted: false }
      end

      private

      def reject_previous_failure!
        status = @agent_run.review_proxy_diagnostics.dig("publication", "publication_status")
        raise Publication::ReviewArtifact::Error, status if %w[incomplete provider_evidence_unavailable].include?(status)
      end

      def verified_receipt?
        Publication::ReviewArtifact.verified_receipt?(@agent_run.review_proxy_diagnostics["publication"])
      end

      def verify_existing_review!
        prefix = "https://github.com/#{repo_full_name}/pull/#{pr_number}#pullrequestreview-"
        id = @agent_run.review_url.to_s.delete_prefix(prefix)
        review = if @agent_run.review_url.to_s.start_with?(prefix) && id.match?(/\A[1-9]\d*\z/)
          bot_client.pull_request_reviews(repo_full_name, pr_number).find do |candidate|
            candidate[:id].to_s == id && bot_logins.include?(candidate[:user_login].to_s.downcase)
          end
        end
        publication = Publication::VerifyDelivery.call(
          client: bot_client, repo: repo_full_name, number: pr_number, review:
        )
        record_and_require_delivery!(publication)
      rescue GithubClient::Error
        publication = Publication::ReviewArtifact.provider_result(
          submission: Publication::ReviewArtifact.submission, review: nil, comments: nil, current_head_sha: nil
        )
        record_and_require_delivery!(publication)
      end

      def record_and_require_delivery!(publication, **diagnostics)
        @agent_run.update!(review_proxy_diagnostics: {
          "outcome" => publication.delivered? ? "succeeded" : publication.status.to_s,
          "publication" => publication.diagnostics.merge(diagnostics).deep_stringify_keys,
          "recorded_at" => Time.current.iso8601
        })
        raise Publication::ReviewArtifact::Error, publication.status unless publication.delivered?
      end

      def already_posted_result
        { review_id: nil, review_url: @agent_run.review_url, already_posted: true }
      end

      def create_review
        bot_client.create_pull_request_review_payload(repo_full_name, pr_number, review_payload)
      rescue GithubClient::ApiError => e
        raise unless pending_review_conflict?(e)

        clear_bot_pending_reviews
        bot_client.create_pull_request_review_payload(repo_full_name, pr_number, review_payload)
      end

      def pending_review_conflict?(error)
        error.status == 422 && error.message.match?(PENDING_REVIEW_ERROR_PATTERN)
      end

      # GitHub allows one pending review per author; an interrupted earlier
      # post leaves one behind and blocks every retry until it is deleted.
      def clear_bot_pending_reviews
        bot_client.pull_request_reviews(repo_full_name, pr_number).each do |review|
          next unless review[:state].to_s.casecmp("PENDING").zero?
          next unless bot_logins.include?(review[:user_login].to_s.downcase)

          bot_client.delete_pending_pull_request_review(repo_full_name, pr_number, review[:id])
        end
      end

      def review_payload
        {
          body: "#{Github::ReviewMarker.body_prefix}#{summary_body}",
          event: "COMMENT",
          commit_id: @commit_sha,
          comments: @comments.map { |comment| comment.slice(*COMMENT_KEYS) }
        }
      end

      # The caller (Pipeline#review_body) has already appended any unanchored
      # findings to @body as bullets, so the only work here is to drop blank
      # bodies and emit a single string.
      def summary_body
        [ @body.presence ].compact.join("\n\n")
      end

      def bot_client
        @bot_client ||= GithubClient.new(token: bot_token)
      end

      def bot_token
        Github::ReviewBotInstallationToken.new(repo_full_name: repo_full_name).fetch
      end

      def bot_logins
        Github::ReviewBotInstallationToken.bot_logins.map(&:downcase)
      end

      def repo_full_name
        @agent_run.project.full_name
      end

      def pr_number
        @agent_run.source_pull_request_number
      end
    end
  end
end
