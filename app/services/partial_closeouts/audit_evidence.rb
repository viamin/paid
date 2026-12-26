# frozen_string_literal: true

require "digest"
require "uri"

module PartialCloseouts
  # Builds the bounded, provenance-labeled inputs for a semantic closeout audit.
  # @spec PARTIAL-CLOSEOUT-047 PARTIAL-CLOSEOUT-057 PARTIAL-CLOSEOUT-074
  class AuditEvidence
    MAX_SOURCE_BODY = 16_000
    MAX_MERGED_PRS = 8
    MAX_PR_BODY = 72_000
    LEGACY_PR_BODY_LIMIT = 6_000
    MAX_RUN_SUMMARY = 3_000
    MAX_VERIFICATION_SUMMARY = 1_000

    # The bounded inputs one audit packet is built from.
    Packet = Struct.new(:closeout, :source, :delivery, :current, :omitted, :closeout_verifications,
      :source_revision, :intent_revision, :coverage, keyword_init: true)

    attr_reader :source_revision, :intent_revision

    def self.call(...) = new(...).call

    # The input coverage a fresh audit would build now, without the assessor
    # payload. A formerly incomplete input is recovered only when this
    # coverage is complete for the same evidence identities.
    # @spec PARTIAL-CLOSEOUT-071
    def self.current_coverage(issue)
      new(issue:, agent_run: nil).coverage
    end

    def self.pr_bodies_for(issue, closeout)
      selected = closeout.merged_prs.last(MAX_MERGED_PRS)
      numbers = selected.map(&:number)
      return {} if numbers.empty?

      rows = Issue.where(project_id: issue.project_id, is_pull_request: true,
        pr_review_phase: "merged", github_number: numbers)
        .pluck(:github_number, :github_html_url, :parent_issue_id, :body)
      rows_by_number = rows.group_by(&:first)
      selected.to_h do |pr|
        candidates = rows_by_number.fetch(pr.number, [])
        row = candidates.find do |_number, url, parent_id, _body|
          url == pr.url || (url.blank? && (parent_id == issue.id || candidates.one?))
        end
        [ [ pr.number, pr.url ], row&.last ]
      end
    end

    def self.legacy_truncated_pr_bodies_for(issue, closeout)
      bodies = pr_bodies_for(issue, closeout)
      closeout.merged_prs.last(MAX_MERGED_PRS).filter_map do |pr|
        next unless bodies[[ pr.number, pr.url ]].to_s.length > LEGACY_PR_BODY_LIMIT

        { "kind" => "merged_pr_body", "status" => "truncated", "pr_number" => pr.number,
          "url" => pr.url, "recovery_owner" => "paid" }
      end
    end

    def initialize(issue:, agent_run:)
      @issue = issue
      @agent_run = agent_run
    end

    def call
      packet = self.packet
      @source_revision = packet.source_revision
      @intent_revision = packet.intent_revision

      {
        source_issue: packet.source,
        merged_prs: packet.delivery,
        omitted_merged_pr_count: packet.omitted,
        closeout_evidence_revision: packet.closeout.digest,
        pr_body_revision: packet.closeout.pr_body_revision,
        current_run_summary: packet.current,
        closeout_verifications: packet.closeout_verifications
      }.to_json
    end

    def coverage
      packet = self.packet
      reasons = source_change_reason
      return packet.coverage if reasons.empty?

      packet.coverage.merge("complete" => false, "reasons" => (packet.coverage.fetch("reasons") + reasons).uniq)
    end

    private

    def packet
      @packet ||= build_packet
    end

    def build_packet
      closeout = Issues::CloseoutEvidence.call(@issue)
      merged_prs = closeout.merged_prs.last(MAX_MERGED_PRS)
      pr_bodies = self.class.pr_bodies_for(@issue, closeout)
      runs = source_runs(merged_prs)
      source = source_issue
      @source_digest = source.delete(:digest)
      closeout_verifications = CloseoutVerifications::Evidence.records_for(@issue)
      delivery = merged_prs.map { |pr| merged_pr(pr, runs[pr.run_id], pr_bodies[[ pr.number, pr.url ]]) }
      current = current_run_summary
      omitted = closeout.merged_prs.size - merged_prs.size
      Packet.new(
        closeout:, source:, delivery:, current:, omitted:, closeout_verifications:,
        source_revision: Assessment.source_revision_for(@issue, closeout_evidence: closeout,
          closeout_verification_evidence: closeout_verifications),
        intent_revision: source.fetch(:intent_revision),
        coverage: coverage_for(source:, delivery:, current:, omitted:, closeout_verifications:)
      )
    end

    def source_runs(merged_prs)
      AgentRun.where(project_id: @issue.project_id, issue_id: @issue.id,
        goal: "create_pr", id: merged_prs.filter_map(&:run_id)).index_by(&:id)
    end

    # @spec PARTIAL-CLOSEOUT-069
    def coverage_for(source:, delivery:, current:, omitted:, closeout_verifications:)
      reasons = []
      reasons << "source_issue_body_truncated" if source[:body_truncated]
      reasons << "merged_prs_omitted" if omitted.positive?
      reasons << "merged_pr_body_missing" if delivery.any? { |pr| pr[:body_missing] }
      reasons << "merged_pr_body_truncated" if delivery.any? { |pr| pr[:body_truncated] }
      reasons << "merged_pr_body_changed_during_audit" if delivery.any? { |pr| pr[:body_changed_during_audit] }
      reasons.concat(verification_reasons(closeout_verifications))
      warnings = []
      warnings << "merged_run_summary_truncated" if delivery.any? { |pr| pr[:run_summary_truncated] }
      warnings << "verification_summary_truncated" if delivery.any? { |pr| pr[:verification_summary_truncated] }
      warnings << "current_run_summary_truncated" if current && current[:truncated]
      { "complete" => reasons.empty?, "reasons" => reasons, "warnings" => warnings,
        "components" => incomplete_components(delivery) }
    end

    def verification_reasons(records)
      reasons = []
      reasons << "closeout_verification_records_omitted" if records.any? { |record| record["omitted_record_count"].to_i.positive? }
      reasons << "closeout_verification_current_criteria_omitted" if records.any? { |record| record["omitted_current_record_count"].to_i.positive? }
      reasons << "closeout_verification_evidence_truncated" if records.any? { |record| record["evidence_truncated"] }
      reasons
    end

    def source_issue
      body = @issue.body.to_s
      {
        number: @issue.github_number,
        title: @issue.title,
        body: body.first(MAX_SOURCE_BODY),
        digest: Digest::SHA256.hexdigest([ @issue.title, body ].join("\0")),
        body_truncated: body.length > MAX_SOURCE_BODY,
        intent_revision: Assessment.intent_revision_for(@issue),
        exception_incident: exception_incident
      }
    end

    # Incident data is provenance for semantic assessment, never delivery
    # evidence. It lets legacy automatically-filed issues receive a bounded
    # repair target without rewriting their original incident report.
    def exception_incident
      incident = ExceptionHandler::RepairTarget.incident_for(@issue)
      return unless incident

      {
        exception_class: incident.exception_class,
        message: AgentRun::ErrorMessageSanitizer.call(text: incident.message).to_s.truncate(2_000),
        subsystem: incident.subsystem,
        context_keys: incident.context.to_h.keys.map(&:to_s).first(20),
        first_seen_at: incident.created_at&.iso8601
      }
    end

    def source_change_reason
      source = Issue.where(id: @issue.id).pick(:title, :body)
      return [] if source.nil?

      digest = Digest::SHA256.hexdigest([ source.first, source.second.to_s ].join("\0"))
      digest == @source_digest ? [] : [ "source_issue_changed_during_audit" ]
    end

    # @spec PARTIAL-CLOSEOUT-069
    def merged_pr(pr, run, body)
      summary = run&.agent_summary_with_stderr_fallback(limit: 200).to_s
      body = body.to_s
      verification = run&.verification_result.to_h || {}
      verification_summary = verification["summary"].to_s
      {
        number: pr.number,
        url: pr.url,
        authoritative_delivery: delivery_identity(pr),
        reviewed_head_sha: pr.reviewed_head_sha,
        body_digest: pr.body_digest,
        body: body.first(MAX_PR_BODY),
        body_missing: body.empty?,
        body_truncated: body.length > MAX_PR_BODY,
        body_changed_during_audit: Digest::SHA256.hexdigest(body) != pr.body_digest,
        originating_run_id: run&.id,
        run_status: run&.status,
        producer_result_commit_sha: run&.result_commit_sha,
        run_summary: summary.first(MAX_RUN_SUMMARY),
        run_summary_missing: summary.empty?,
        run_summary_truncated: summary.length > MAX_RUN_SUMMARY,
        verification_status: verification["status"],
        verification_summary: verification_summary.first(MAX_VERIFICATION_SUMMARY),
        verification_missing: verification.empty?,
        verification_summary_truncated: verification_summary.length > MAX_VERIFICATION_SUMMARY
      }
    end

    # This identity is supplied as data for semantic assessment and is the only
    # merge-bound target an assessment may propose for native verification.
    def delivery_identity(pr)
      return { status: "unknown", reason: "merged_revision_unavailable" } if pr.revision.blank?

      { status: "confirmed", repository: repository_for(pr.url), pull_request_number: pr.number,
        merge_commit_sha: pr.revision }
    end

    def repository_for(url)
      uri = URI.parse(url)
      return unless uri.host == "github.com"

      owner, repo, = uri.path.delete_prefix("/").split("/")
      "#{owner}/#{repo}" if owner.present? && repo.present?
    rescue URI::InvalidURIError
      nil
    end

    def incomplete_components(delivery)
      delivery.filter_map do |pr|
        next unless pr[:body_truncated]

        { "kind" => "merged_pr_body", "status" => "truncated", "pr_number" => pr[:number],
          "url" => pr[:url], "recovery_owner" => "paid" }
      end
    end

    def current_run_summary
      return unless @agent_run&.goal == "create_pr"

      summary = @agent_run.agent_summary_with_stderr_fallback(limit: 200).to_s
      { text: summary.first(MAX_RUN_SUMMARY), missing: summary.empty?, truncated: summary.length > MAX_RUN_SUMMARY }
    end
  end
end
