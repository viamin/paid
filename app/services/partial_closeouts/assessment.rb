# frozen_string_literal: true

require "digest"

module PartialCloseouts
  # Presents a persisted semantic closeout assessment alongside current,
  # deterministic evidence. It deliberately never reassesses on an Inbox read:
  # stale means the operator can see that a bounded audit is needed, not that
  # current implementation or a closed child completed a criterion.
  # @spec PARTIAL-CLOSEOUT-023 PARTIAL-CLOSEOUT-032
  class Assessment
    Result = Data.define(:assessment, :criteria, :source_revision, :current_source_revision,
      :intent_revision, :assessed_at, :stale, :next_action) do
      def stale? = stale

      def closeout_state
        return "audit_pending" if stale?
        return "unmet_criteria" unless PartialCloseouts::Assessment.input_complete?(assessment)
        return "unmet_criteria" unless PartialCloseouts::Assessment.inventory_complete?(assessment)
        return "accepted_awaiting_github_closure" if criteria.present? && criteria.all? { |criterion| criterion["state"] == "satisfied" } && Array(assessment["gaps"]).empty?

        "unmet_criteria"
      end
    end

    def self.call(...) = new(...).call

    def self.stale?(issue:, assessment:, source_revision:)
      assessment.blank? || assessment["source_revision"] != source_revision ||
        assessment["intent_revision"] != intent_revision_for(issue)
    end

    # @spec PARTIAL-CLOSEOUT-048
    def self.persisted_for(issues)
      return {} if issues.empty?

      latest = AgentRun.where(issue_id: issues.map(&:id)).where("reconciliation ? 'assessment'")
        .select("DISTINCT ON (agent_runs.issue_id) agent_runs.issue_id, agent_runs.reconciliation")
        .order("agent_runs.issue_id, agent_runs.id DESC")
      AgentRun.from("(#{latest.to_sql}) agent_runs").pluck(:issue_id, :reconciliation).to_h.transform_values do |reconciliation|
        assessment = reconciliation.to_h["assessment"]
        assessment.is_a?(Hash) ? assessment.deep_stringify_keys : {}
      end
    end

    # The assessed revision is the head the verdict describes. A recovery may
    # publish a head that differs from the run's recorded result commit, so the
    # snapshot names the revision it was decided for.
    # @spec PARTIAL-CLOSEOUT-073
    def self.snapshot(agent_run, assessment, assessed_revision: nil)
      payload = assessment.to_h.deep_stringify_keys
      input_revisions = payload.delete("audit_input_revisions")
      input_revisions = {} unless input_revisions.is_a?(Hash)
      evidence_run = source_pull_request_evidence_run_for(agent_run)
      payload.merge(
        "source_revision" => input_revisions["source"].presence || source_revision_for(agent_run.issue),
        "intent_revision" => input_revisions["intent"].presence || intent_revision_for(agent_run.issue),
        "verification_revision" => verification_revision_for(evidence_run),
        "pr_head_sha" => assessed_revision.presence || evidence_run.result_commit_sha,
        "criterion_inventory" => inventory_from(payload),
        "assessed_at" => Time.current.iso8601
      )
    end

    # The assessor owns semantic scope. This structural boundary preserves the
    # resulting identities so a later audit cannot make one disappear.
    # @spec PARTIAL-CLOSEOUT-066
    def self.inventory_from(assessment)
      supplied = assessment["criterion_inventory"]
      valid_inventory?(supplied) ? supplied : []
    end

    def self.inventory_id(issue:, intent_revision:, criterion:)
      Digest::SHA256.hexdigest([ issue.id, intent_revision, criterion ].join("\0"))
    end

    def self.valid_inventory?(inventory)
      inventory.is_a?(Array) && inventory.present? && inventory.all? do |entry|
        entry.is_a?(Hash) && entry["id"].to_s.strip.present? && entry["criterion"].to_s.strip.present?
      end && inventory.map { |entry| entry["id"] }.uniq.size == inventory.size &&
        normalized_criteria(inventory).size == inventory.size
    end

    def self.inventory_complete?(assessment)
      inventory = assessment["criterion_inventory"]
      criteria = assessment["criteria"]
      return false unless current_inventory?(assessment) && criteria.is_a?(Array)

      expected = inventory.to_h { |entry| [ entry["id"], entry["criterion"] ] }
      inventory_by_criterion = inventory.to_h { |entry| [ entry["criterion"], entry["id"] ] }
      actual = criteria.filter_map do |criterion|
        next unless criterion.is_a?(Hash)

        id = criterion["criterion_id"].presence || inventory_by_criterion[criterion["criterion"]]
        [ id, criterion["criterion"] ] if id.present?
      end
      actual.size == expected.size && actual.uniq.size == actual.size && actual.to_h == expected
    end

    def self.current_inventory_for(issue)
      intent_revision = intent_revision_for(issue)
      required_scope = recorded_scope_for(issue)
      AgentRun.where(issue:).where("reconciliation ? 'assessment'").order(id: :desc).each do |run|
        assessment = run.reconciliation.to_h["assessment"].to_h.deep_stringify_keys
        next unless assessment["intent_revision"] == intent_revision && current_inventory?(assessment)
        next unless (required_scope - recorded_inventory(assessment)).empty?

        return assessment["criterion_inventory"]
      end
      []
    end

    # A self-consistent recent record cannot retire another recorded obligation.
    # @spec PARTIAL-CLOSEOUT-066
    def self.recorded_scope_complete?(issue:, assessment:, recorded_scope: nil)
      return false unless current_inventory?(assessment)

      ((recorded_scope || recorded_scope_for(issue)) - recorded_inventory(assessment)).empty?
    end

    # Unchanged intent retains every recorded obligation. Neither a newer
    # record nor the extraction capacity can silently retire part of its scope.
    # @spec PARTIAL-CLOSEOUT-066
    def self.recorded_scope_for(issue)
      recorded_scopes_for([ issue ]).fetch(issue.id)
    end

    # Project scope identities only, rather than loading transcript/evidence
    # payloads. Batch consumers share this query across their issue set.
    # @spec PARTIAL-CLOSEOUT-066 OPERATOR-INBOX-016
    def self.recorded_scopes_for(issues)
      scopes = issues.to_h { |issue| [ issue.id, [] ] }
      return scopes if issues.empty?

      revisions = issues.to_h { |issue| [ issue.id, intent_revision_for(issue) ] }
      fields = [ "reconciliation->'assessment'->>'intent_revision'",
        "reconciliation->'assessment'->'criterion_inventory'",
        "jsonb_path_query_array(reconciliation, '$.assessment.criteria[*].criterion')" ].map { |field| Arel.sql(field) }
      rows = AgentRun.where(issue_id: scopes.keys).where("reconciliation ? 'assessment'")
        .group(:issue_id, *fields).order(Arel.sql("MIN(agent_runs.id)"))
        .pluck(:issue_id, *fields)
      rows.each do |issue_id, revision, inventory, criteria|
        next unless revisions.fetch(issue_id) == revision

        assessment = { "criterion_inventory" => inventory,
          "criteria" => Array(criteria).map { |criterion| { "criterion" => criterion } } }
        scopes.fetch(issue_id).concat(recorded_scope(assessment))
      end
      # @spec PARTIAL-CLOSEOUT-077
      DesignDeliveryAuthorization.where(issue_id: scopes.keys).where.not(merged_sha: nil)
        .pluck(:issue_id, :intent_revision, :criteria).each do |issue_id, revision, criteria|
          next unless revisions.fetch(issue_id) == revision

          scopes.fetch(issue_id).concat(criteria + [ DesignDeliveryAuthorization::DESIGN_SCOPE_CRITERION ])
        end
      scopes.transform_values(&:uniq)
    end

    def self.recorded_scope(assessment)
      (recorded_inventory(assessment) + recorded_criteria(assessment)).uniq
    end

    def self.recorded_inventory(assessment)
      return [] unless valid_inventory?(assessment["criterion_inventory"])

      normalized_criteria(assessment["criterion_inventory"])
    end

    def self.recorded_criteria(assessment)
      normalized_criteria(assessment["criteria"])
    end

    def self.normalized_criteria(criteria)
      Array(criteria).filter_map { |criterion|
        text = criterion["criterion"].to_s.strip if criterion.is_a?(Hash)
        text if text.present?
      }.uniq
    end

    # An inventory is authoritative only after the separate source-intent
    # assessment bound it to this revision. A legacy criterion list can remain
    # visible, but it is no accepted projection: it cannot seed or authorize a
    # reduced completion assessment, and it asks the bounded audit path for a
    # current inventory instead.
    # @spec PARTIAL-CLOSEOUT-066
    def self.current_inventory?(assessment)
      valid_inventory?(assessment["criterion_inventory"]) &&
        assessment["criterion_inventory_source_revision"] == assessment["intent_revision"]
    end

    # A recorded inventory that is not bound to this intent revision cannot be
    # reused for it, so it asks for a bounded refresh instead. A record without
    # any inventory keeps the existing refusal: it carries no scope to refresh
    # from, and treating it as refreshable would let one evidence generation
    # queue audit after audit for a record that can never gain provenance.
    # @spec PARTIAL-CLOSEOUT-066
    def self.provenance_mismatch?(assessment)
      valid_inventory?(assessment["criterion_inventory"]) &&
        assessment["criterion_inventory_source_revision"] != assessment["intent_revision"]
    end

    # A report-only acceptance audit has no result commit of its own. Bind its
    # head and verification revision to the latest producing or follow-up run
    # for the exact source PR so both merge comparisons use one evidence source.
    # @spec PARTIAL-CLOSEOUT-050
    def self.source_pull_request_evidence_run_for(agent_run)
      return agent_run if agent_run.result_commit_sha.present?

      source_run = agent_run.issue.agent_runs.where(goal: "create_pr")
        .where.not(pull_request_number: nil).order(id: :desc).first
      return agent_run unless source_run

      latest_source_pull_request_evidence_run_for(
        project: source_run.project, pull_request_number: source_run.pull_request_number
      ) || agent_run
    end

    def self.latest_source_pull_request_evidence_run_for(project:, pull_request_number:)
      runs = AgentRun.where(project:, goal: "create_pr").where.not(result_commit_sha: nil)
      runs.where(pull_request_number:).or(runs.where(source_pull_request_number: pull_request_number))
        .order(id: :desc).first
    end

    def self.verification_revision_for(agent_run)
      Digest::SHA256.hexdigest(agent_run.verification_result.to_h.to_json)
    end

    def self.intent_revision_for(issue)
      Digest::SHA256.hexdigest([ issue.title, issue.body ].map(&:to_s).join("\0"))
    end

    def self.input_complete?(assessment)
      return true unless assessment.key?("input_coverage")

      coverage = assessment["input_coverage"]
      coverage.is_a?(Hash) && coverage["complete"] == true
    end

    # @spec PARTIAL-CLOSEOUT-047 PARTIAL-CLOSEOUT-057
    def self.source_revision_for(issue, closeout_evidence: Issues::CloseoutEvidence.call(issue), technical_evidence: nil,
      trusted_measurement_evidence: nil, closeout_verification_evidence: nil)
      prerequisite_revision = TechnicalPrerequisites::Evidence.revision_for(issue, records: technical_evidence)
      measurement_revision = TrustedMeasurements::Evidence.revision_for(issue, records: trusted_measurement_evidence)
      verification_revision = CloseoutVerifications::Evidence.revision_for(issue, records: closeout_verification_evidence)
      revisions = [ closeout_evidence.digest, closeout_evidence.pr_body_revision,
        prerequisite_revision, measurement_revision, verification_revision ].compact

      return closeout_evidence.digest if revisions.one?

      Digest::SHA256.hexdigest(revisions.join("\0"))
    end

    def self.source_revisions_for(issues)
      closeout_evidence = Issues::CloseoutEvidence.results_for(issues)
      technical_evidence = TechnicalPrerequisites::Evidence.records_for_issues(issues)
      trusted_evidence = TrustedMeasurements::Evidence.records_for_issues(issues)
      verification_evidence = CloseoutVerifications::Evidence.records_for_issues(issues)

      issues.to_h do |issue|
        revision = source_revision_for(issue, closeout_evidence: closeout_evidence.fetch(issue.id),
          technical_evidence: technical_evidence.fetch(issue.id),
          trusted_measurement_evidence: trusted_evidence.fetch(issue.id),
          closeout_verification_evidence: verification_evidence.fetch(issue.id))
        [ issue.id, revision ]
      end
    end

    # @spec OPERATOR-INBOX-016
    def initialize(issue, evidence: nil, technical_evidence: nil, trusted_measurement_evidence: nil,
      closeout_verification_evidence: nil, persisted_assessment: nil, recorded_scope: nil)
      @issue = issue
      @evidence = evidence
      @technical_evidence = technical_evidence
      @trusted_measurement_evidence = trusted_measurement_evidence
      @closeout_verification_evidence = closeout_verification_evidence
      @persisted_assessment = persisted_assessment
      @recorded_scope = recorded_scope
    end

    def call
      Result.new(
        assessment: assessment,
        criteria: criteria,
        source_revision: assessment["source_revision"],
        current_source_revision: current_source_revision,
        intent_revision: assessment["intent_revision"],
        assessed_at: assessment["assessed_at"],
        stale: stale?,
        next_action: next_action
      )
    end

    private

    attr_reader :issue

    def assessment
      @assessment ||= @persisted_assessment || latest_run&.reconciliation.to_h
        &.fetch("assessment", {})&.deep_stringify_keys || {}
    end

    def latest_run
      @latest_run ||= issue.agent_runs.where(
        "reconciliation ? 'assessment' OR reconciliation ? 'acceptance_audit_failure'"
      )
        .select(:reconciliation).order(id: :desc).first
    end

    def criteria
      # Defense-in-depth: a non-Hash entry that slipped past the
      # Llm::AnalyzePartialCloseout validator (e.g. a legacy / pre-PR row
      # persisted before validation ran) would NoMethodError on
      # `String#merge`. Drop those entries instead of crashing the render
      # (#4208 review).
      @criteria ||= raw_criteria.filter_map do |criterion|
        present_criterion(criterion) if criterion.is_a?(Hash)
      end + missing_scope.map do |criterion|
        { "criterion" => criterion, "state" => "unknown",
          "criterion_id" => self.class.inventory_id(issue:, intent_revision: self.class.intent_revision_for(issue), criterion:) }
      end
    end

    def missing_scope
      @missing_scope ||= (@recorded_scope || self.class.recorded_scope_for(issue)) - self.class.recorded_criteria(assessment)
    end

    def raw_criteria
      criteria = assessment["criteria"]
      return criteria if criteria.is_a?(Array)

      Array(assessment["gaps"]).filter_map { |gap| gap.is_a?(Hash) ? gap.merge("state" => "unmet") : nil }
    end

    def present_criterion(criterion)
      criterion.merge("criterion_id" => inventory_id_for(criterion),
        "state" => valid_state(criterion["state"]), "owner" => owner_for(criterion)).compact
    end

    def inventory_id_for(criterion)
      criterion_inventory_by_name[criterion["criterion"]]
    end

    def criterion_inventory_by_name
      @criterion_inventory_by_name ||= self.class.inventory_from(assessment).to_h do |entry|
        [ entry["criterion"], entry["id"] ]
      end
    end

    def valid_state(state)
      Llm::AnalyzePartialCloseout::VALID_STATES.include?(state) ? state : "unknown"
    end

    def owner_for(criterion)
      number = criterion["owner_issue_number"].to_i
      return if number.zero?

      owner = owners_by_number[number]
      { "number" => number, "url" => owner&.github_url, "open" => owner&.github_state == "open" }
    end

    def owners_by_number
      @owners_by_number ||= issue.project.issues.where(github_number: owner_numbers).index_by(&:github_number)
    end

    def owner_numbers
      raw_criteria.filter_map { |criterion| criterion["owner_issue_number"].to_i.presence }
    end

    def stale?
      self.class.stale?(issue:, assessment:, source_revision: current_source_revision)
    end

    def current_source_revision
      @current_source_revision ||= self.class.source_revision_for(
        issue,
        closeout_evidence: @evidence || Issues::CloseoutEvidence.call(issue),
        technical_evidence: @technical_evidence,
        trusted_measurement_evidence: @trusted_measurement_evidence,
        closeout_verification_evidence: @closeout_verification_evidence
      )
    end

    def next_action
      return { "kind" => "fresh_audit", "explanation" => "The recorded assessment is stale; request a bounded acceptance audit before treating work as complete." } if stale?
      return incomplete_input_action unless self.class.input_complete?(assessment)
      return { "kind" => "fresh_audit", "explanation" => "The assessment omits recorded source obligations; request a bounded complete-scope acceptance audit." } if missing_scope.any?

      # Defense-in-depth: a non-Hash `next_action` value would NoMethodError
      # on `String#to_h` and crash every Inbox render that touches the
      # issue. Treat it as absent and fall back to the inferred action
      # (#4208 review).
      persisted = assessment["next_action"]
      return inferred_next_action unless persisted.is_a?(Hash)

      persisted = persisted.deep_stringify_keys
      return persisted if persisted["kind"].present? && persisted["explanation"].present?

      inferred_next_action
    end

    # @spec PARTIAL-CLOSEOUT-069
    def incomplete_input_action
      coverage = assessment["input_coverage"]
      components = Array(coverage.is_a?(Hash) ? coverage["components"] : nil).filter_map do |component|
        component.deep_stringify_keys if component.is_a?(Hash)
      end
      if coverage.is_a?(Hash) && !coverage.key?("components") && Array(coverage["reasons"]).include?("merged_pr_body_truncated")
        components = AuditEvidence.legacy_truncated_pr_bodies_for(issue, @evidence || Issues::CloseoutEvidence.call(issue))
      end
      pr_bodies = components.select do |component|
        component["kind"] == "merged_pr_body" && component["status"] == "truncated"
      end
      return generic_incomplete_input_action if pr_bodies.empty?

      numbers = pr_bodies.filter_map { |component| component["pr_number"] }.map { |number| "##{number}" }.join(", ")
      {
        "kind" => "refresh_merged_pr_evidence",
        "explanation" => "Paid must retrieve the complete merged PR description for #{numbers} within the bounded audit input before another acceptance audit.",
        "recovery_owner" => "paid",
        "affected_components" => pr_bodies,
        "after_recovery" => substantive_next_action
      }
    end

    def generic_incomplete_input_action
      { "kind" => "supply_evidence", "explanation" => "The audit input is incomplete; provide the identified missing evidence before requesting another audit.",
        "after_recovery" => substantive_next_action }
    end

    def substantive_next_action
      persisted = assessment["next_action"]
      return persisted.deep_stringify_keys if persisted.is_a?(Hash) && persisted["kind"].present? && persisted["explanation"].present?

      inferred_next_action
    end

    def inferred_next_action
      if criteria.present? && criteria.all? { |criterion| criterion["state"] == "satisfied" } && Array(assessment["gaps"]).empty?
        return { "kind" => "close_on_github", "explanation" => "Every current criterion is satisfied; an authorized operator may close the GitHub issue." }
      end

      if criteria.any? { |criterion| criterion["prerequisite_kind"].in?(%w[human external]) }
        { "kind" => "supply_evidence", "explanation" => "Human or external evidence is required before another agent run can help." }
      elsif criteria.any? { |criterion| criterion.dig("owner", "open") }
        { "kind" => "wait_for_owner", "explanation" => "Open follow-up work already owns the remaining criterion; another run would duplicate it." }
      elsif criteria.any? { |criterion| criterion["state"] == "unmet" }
        { "kind" => "continue_implementation", "explanation" => "No current owner covers the unmet implementation work." }
      else
        { "kind" => "fresh_audit", "explanation" => "Missing criterion evidence is not completion; request a bounded acceptance audit." }
      end
    end
  end
end
