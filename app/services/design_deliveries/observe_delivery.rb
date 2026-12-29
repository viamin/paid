# frozen_string_literal: true

module DesignDeliveries
  # @spec AUTO-MERGE-023 PARTIAL-CLOSEOUT-075
  class ObserveDelivery
    def self.call(authorization:, remote:)
      return false unless remote.merged == true && remote.head.sha == authorization.head_sha &&
        remote.merge_commit_sha.to_s.match?(/\A[0-9a-f]{40}\z/i)

      authorization.with_lock do
        return false unless authorization.current?
        return false if authorization.merged_sha.present? && authorization.merged_sha != remote.merge_commit_sha

        authorization.update!(merged_sha: remote.merge_commit_sha)
        pr = authorization.pull_request
        pr.update!(github_state: "closed", pr_review_phase: "merged", merged_commit_sha: remote.merge_commit_sha,
          github_html_url: SharedDeliveryEvidenceAssociation.canonical_url_for(pr))
        authorization.issue.with_lock do
          existing = authorization.issue.shared_delivery_evidence_associations.find_by(revoked_at: nil)
          return existing.current? && existing.pull_request_id == pr.id if existing

          # Issue sync can record the authorized merge's closing keyword before
          # this retry first attaches evidence, so the delegated delivery
          # admits its already-closed named target instead of raising through
          # the open-only operator path. The report-only audit and guarded
          # closeout still decide acceptance.
          Issues::AssociateSharedDeliveryEvidence.call(issue: authorization.issue, pull_request: pr,
            actor: authorization.authorized_by, admit_closed_source: authorization.issue.github_state == "closed")
        end
      end
      true
    end
  end
end
