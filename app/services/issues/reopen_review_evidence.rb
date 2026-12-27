# frozen_string_literal: true

require "digest"

module Issues
  # Compares the reviewed scope of a managed repair, excluding observations.
  # @spec ISSUE-REOPEN-REVIEW-006
  class ReopenReviewEvidence
    def initialize(issue)
      @issue = issue
    end

    def scope(repair: managed_repair, body: issue.body, title: issue.title)
      return unless issue.trusted? && repair
      return unless repair.project_id == issue.project_id && repair.github_issue_number == issue.github_number

      marker = "<!-- pghero-overview-repair: #{repair.repair_key} -->"
      return unless body.to_s.split(marker, -1).size == 2

      # The scanner owns everything after this boundary. The prefix includes
      # authored intent and the generated instructions, rationale and database.
      intent = body.to_s.split("\n## Covered observations\n", 2).first.strip
      contract = {
        issue_id: issue.id, project_id: issue.project_id, title:, intent:,
        repair: [ repair.id, repair.repair_key, repair.database, repair.title, repair.instructions, repair.rationale ],
        findings: repair.findings.order(:database, :finding_key).pluck(:database, :finding_key, :finding_type),
        acceptance: repair.acceptance_evidence.slice("requirement", "source")
      }
      { "version" => 1, "digest" => Digest::SHA256.hexdigest(JSON.generate(contract)) }
    end

    def record_publication(repair:, github_issue:)
      return false unless valid_response?(github_issue)

      revision = revision_timestamp(github_issue.updated_at)&.getutc&.iso8601
      return false unless revision

      issue.with_lock do
        reviewed_scope = scope(repair:, body: github_issue.body, title: github_issue.title)
        decision = current_decision(reviewed_scope)
        next false unless decision

        publication = record("scanner_publication", reviewed_scope,
          "decision_event_id" => decision.id, "repair_id" => repair.id,
          "body_sha256" => Digest::SHA256.hexdigest(github_issue.body),
          "revision" => revision)
        if issue.paid_state == "new" && resumable?
          record("retain_intent", reviewed_scope,
            "decision_event_id" => decision.id, "publication_event_id" => publication.id,
            "revision" => revision)
        end
        true
      end
    end

    def retain_intent(previous_revision:)
      issue.with_lock do
        next false unless resumable?
        next false unless issue.github_updated_at.respond_to?(:iso8601)

        reviewed_scope = scope
        decision = current_decision(reviewed_scope)
        next false unless decision

        publication = events.where("metadata ->> 'reopen_review' = ?", "scanner_publication").order(id: :desc).first
        next false unless matching_publication?(publication, decision, reviewed_scope)
        next false if events.where("metadata ->> 'publication_event_id' = ?", publication.id.to_s).exists?
        if previous_revision && issue.github_updated_at < previous_revision
          record("reject_stale_publication", reviewed_scope, "publication_event_id" => publication.id)
          next false
        end

        record("retain_intent", reviewed_scope,
          "decision_event_id" => decision.id, "publication_event_id" => publication.id,
          "revision" => issue.github_updated_at.getutc.iso8601)
        attributes = { paid_state: "new" }
        attributes[:manual_review_reason] = nil if issue.manual_review_reason == Issue::REOPEN_REVIEW_REQUIRED_REASON
        issue.update!(attributes)
        true
      end
    end

    private

    attr_reader :issue

    def managed_repair
      repairs = PgHeroOverviewRepair.where(project_id: issue.project_id,
        github_issue_number: issue.github_number, managed_issue: true).limit(2).to_a
      repairs.sole if repairs.one?
    end

    def events
      AccountActivityEvent.where(account_id: issue.project.account_id, subject: issue, action: "issue.updated")
    end

    def current_decision(reviewed_scope)
      return unless reviewed_scope

      decision = events.where("metadata ->> 'reopen_review' = ?", "resume_work").order(id: :desc).first
      return unless decision&.actor && decision.metadata["reopen_review_scope"] == reviewed_scope
      return unless ProjectPolicy.new(decision.actor, issue.project).run_agent?

      decision
    end

    def valid_response?(response)
      return false unless %i[id number title body state updated_at].all? { |key| response.respond_to?(key) }
      return false unless response.id == issue.github_issue_id && response.number == issue.github_number

      response.state == "open" && response.body.is_a?(String) && response.title.present?
    end

    def revision_timestamp(value)
      return value if value.respond_to?(:getutc)

      Time.iso8601(value) if value.is_a?(String)
    rescue ArgumentError
      nil
    end

    def resumable?
      return false unless issue.github_state == "open" && !issue.is_pull_request?
      return false unless %w[new completed].include?(issue.paid_state) || issue.reopen_review_pending?

      !issue.agent_runs.where(status: AgentRun::UNFINISHED_STATUSES).exists?
    end

    def matching_publication?(publication, decision, reviewed_scope)
      return false unless publication && publication.id > decision.id && publication.actor_id.nil?

      publication.metadata.values_at("decision_event_id", "reopen_review_scope", "revision", "body_sha256") == [
        decision.id, reviewed_scope, issue.github_updated_at.getutc.iso8601, Digest::SHA256.hexdigest(issue.body.to_s)
      ]
    end

    def record(kind, reviewed_scope, details)
      events.create!(metadata: details.merge("reopen_review" => kind, "reopen_review_scope" => reviewed_scope))
    end
  end
end
