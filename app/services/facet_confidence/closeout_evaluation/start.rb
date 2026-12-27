# frozen_string_literal: true

module FacetConfidence
  module CloseoutEvaluation
    # Starts (or resumes) a facet-confidence closeout evaluation for one
    # evidence generation: the tuple of the originating issue, the frozen
    # corpus manifest digest, and the closeout's recorded source revision.
    # Repeated Start actions reuse the existing evaluation instead of
    # duplicating it; a changed corpus digest or source revision starts a
    # NEW generation, superseding the old one rather than mutating or
    # refreezing it — that new generation is the recovery route a stale
    # reconciliation points to. The entry point stays blocked while the
    # closeout records unresolved blockers, and the operator who starts
    # becomes the sole reference judge.
    # @spec FACET-CONFIDENCE-020
    # @spec FACET-CONFIDENCE-023
    class Start
      CollectionBinding = Data.define(:issue, :prerequisite_identity)

      Result = Data.define(:success, :error, :evaluation, :resumed) do
        def success? = success
      end

      def self.call(...) = new(...).call

      def initialize(project:, issue:, actor:, status: nil, collection_binding: nil)
        @project = project
        @issue = issue
        @actor = actor
        @status = status
        @collection_binding = collection_binding
      end

      def call
        return failure("the originating work item must belong to this project") unless @issue.project_id == @project.id
        return failure("an authenticated operator must start the evaluation") if @actor.blank?

        return failure("the reference collection work item must be an open native child of this closeout") unless valid_collection_issue?

        blockers = admission_blockers
        return failure("the closeout entry point is blocked until its recorded prerequisites resolve: #{blockers.map(&:message).join(' ')}") if blockers.any?

        corpus = FacetConfidence::Corpus.new(path: CloseoutEvaluationPacket::MANIFEST_PATH)
        identity = corpus.identity
        digest = corpus.content_digest
        existing = FacetConfidenceEvaluation.find_by(issue: @issue, corpus_digest: digest, source_revision: revision)
        return resume(existing) if existing

        evaluation = FacetConfidenceEvaluation.create!(
          project: @project,
          issue: @issue,
          collection_issue: collection_issue,
          collection_prerequisite_identity: collection_prerequisite_identity,
          status: "labeling",
          corpus_path: CloseoutEvaluationPacket::MANIFEST_PATH,
          corpus_digest: digest,
          corpus_version: identity.fetch("corpus_version"),
          rubric_version: identity.fetch("rubric_version"),
          model_version: identity.fetch("model_version"),
          source_revision: revision,
          created_by: @actor
        )
        log_started(evaluation, resumed: false)
        Result.new(success: true, error: nil, evaluation: evaluation, resumed: false)
      rescue FacetConfidence::Corpus::MissingManifest,
             FacetConfidence::AssessmentCorpusLedger::InvalidLedger => error
        failure(error.message)
      rescue ActiveRecord::RecordInvalid => error
        failure(error.record.errors.full_messages.to_sentence)
      rescue ActiveRecord::RecordNotUnique
        # Two operators starting the same evidence generation concurrently both
        # pass the find_by above; the unique (issue, corpus_digest,
        # source_revision) index keeps exactly one evaluation, so the loser
        # resumes the winner's row instead of surfacing the index race as a
        # 500.
        winner = FacetConfidenceEvaluation.find_by(issue: @issue, corpus_digest: digest, source_revision: revision)
        return failure("an evaluation for this evidence generation already exists; start again to resume it") if winner.nil?

        resume(winner)
      end

      private

      attr_reader :project, :issue, :actor, :status, :collection_binding

      delegate :issue, :prerequisite_identity, to: :collection_binding, prefix: :collection, allow_nil: true

      # The generation key pins the revision the closeout's recorded
      # assessment covers — the same revision the packet displays and the
      # reconciliation compares against. find_by(source_revision: nil)
      # matches IS NULL, so an unassessed closeout keeps one generation too.
      def revision
        @revision ||= PartialCloseouts::Assessment.call(@issue).source_revision
      end

      def closeout_status
        @status || Issues::CloseoutStatus.call(@issue)
      end

      def collection_status
        return closeout_status unless collection_issue

        Issues::CloseoutStatus.call(collection_issue)
      end

      def admission_blockers
        return collection_status.blockers.reject { |blocker| evaluation_escalation_blocker?(blocker) } unless collection_issue

        parent_blockers + collection_blockers
      end

      def parent_blockers
        closeout_status.blockers.reject do |blocker|
          evaluation_escalation_blocker?(blocker) || circular_child_blocker?(blocker)
        end
      end

      def collection_blockers
        collection_status.blockers.reject do |blocker|
          evaluation_escalation_blocker?(blocker) || circular_child_blocker?(blocker)
        end
      end

      # Only the named collection child and its explicitly dependent
      # measurement work can be exempted. Any other child remains a parent or
      # collection admission blocker, as do blockers without child evidence.
      def circular_child_blocker?(blocker)
        values, allowed = case blocker.code
        when :open_native_children
          [ Array(blocker.evidence&.fetch("children", nil)).filter_map { |child| child["id"] }, circular_child_ids ]
        when :unmet_prerequisites
          [ Array(blocker.evidence&.fetch("prerequisites", nil)), circular_child_labels ]
        else
          return false
        end
        values.any? && (values - allowed).empty?
      end

      def circular_child_ids
        @circular_child_ids ||= begin
          child_ids = Issue.where(project: project, parent_issue_id: [ issue.id, collection_issue.id ], github_state: "open").pluck(:id)
          dependent_ids = IssueDependency.where(issue_id: child_ids, depends_on_issue_id: collection_issue.id).pluck(:issue_id)
          [ collection_issue.id, *dependent_ids ]
        end
      end

      def circular_child_labels
        @circular_child_labels ||= Issue.where(id: circular_child_ids).pluck(:github_number).map { |number| "##{number}" }
      end

      def valid_collection_issue?
        collection_issue.nil? || (collection_prerequisite_identity.present? && collection_issue.project_id == project.id && !collection_issue.is_pull_request? &&
          collection_issue.parent_issue_id == issue.id && collection_issue.github_state == "open")
      end

      def resume(evaluation)
        evaluation.with_lock do
          return failure("this evaluation generation belongs to a different reference collection prerequisite") if different_collection_owner?(evaluation)
          return failure("this evaluation generation already has collection activity and cannot be assigned to a collection work item") if unsafe_to_bind?(evaluation)

          evaluation.update!(collection_issue:, collection_prerequisite_identity:) if collection_issue && evaluation.collection_issue_id.nil?
          evaluation.update!(collection_prerequisite_identity:) if collection_issue && evaluation.collection_issue_id == collection_issue.id &&
            evaluation.collection_prerequisite_identity.nil?
        end
        Result.new(success: true, error: nil, evaluation:, resumed: true)
      end

      def different_collection_owner?(evaluation)
        collection_issue && evaluation.collection_issue_id && (evaluation.collection_issue_id != collection_issue.id ||
          evaluation.collection_prerequisite_identity.present? && evaluation.collection_prerequisite_identity != collection_prerequisite_identity)
      end

      def unsafe_to_bind?(evaluation)
        collection_issue && evaluation.collection_issue_id.nil? && (!evaluation.labeling? || evaluation.labels.exists?)
      end

      # The typed escalation is cleared by this exact evaluation. It must not
      # block its own authorized start, while every unrelated closeout blocker
      # continues to fail closed.
      def evaluation_escalation_blocker?(blocker) = InboxEscalation.resolves_blocker?(blocker)

      def log_started(evaluation, resumed:)
        Rails.logger.info(
          message: "facet_confidence.closeout_evaluation_started",
          project_id: @project.id,
          issue_id: @issue.id,
          facet_confidence_evaluation_id: evaluation.id,
          corpus_version: evaluation.corpus_version,
          actor_user_id: @actor.id,
          resumed: resumed
        )
      end

      def failure(message)
        Result.new(success: false, error: message, evaluation: nil, resumed: false)
      end
    end
  end
end
