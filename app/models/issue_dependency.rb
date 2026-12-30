# frozen_string_literal: true

class IssueDependency < ApplicationRecord
  DECLARATION_MILESTONES = %w[implementation acceptance deployment].freeze

  after_commit :enqueue_partial_closeout_projection, on: [ :create, :update, :destroy ]
  attr_accessor :cycle_provenance
  belongs_to :issue
  belongs_to :depends_on_issue, class_name: "Issue", optional: true

  validates :depends_on_issue_id, uniqueness: { scope: :issue_id }, if: :local?
  validates :depends_on_issue, presence: true, if: :local?
  validates :depends_on_owner, uniqueness: {
    scope: %i[issue_id depends_on_repo depends_on_number],
    case_sensitive: false
  }, if: :external?
  validates :depends_on_number, numericality: { only_integer: true, greater_than: 0 }, if: :external?
  validates :declaration_milestone, inclusion: { in: DECLARATION_MILESTONES }
  validate :not_self_referential
  validate :must_have_local_or_external_ref
  validate :local_and_external_mutually_exclusive
  validate :local_dep_within_same_account
  validate :does_not_create_blocking_cycle

  before_validation :normalize_external_ref

  # A dependency edge pointing at the dependent's own umbrella (parent
  # issue) is a contextual parent reference, not a prerequisite: the
  # umbrella's sub-issue machinery already governs that work in the other
  # direction. Treating the edge as blocking would deadlock the pair — the
  # umbrella waits for its children while the child waits for the umbrella.
  # Callers must have the dependent `issues` row joined for the condition
  # to resolve. @spec AUTO-PICK-QUEUE-009
  PARENT_REFERENCE_EXCLUSION_CONDITION =
    "issues.parent_issue_id IS DISTINCT FROM issue_dependencies.depends_on_issue_id"
  scope :excluding_parent_references, -> { where(PARENT_REFERENCE_EXCLUSION_CONDITION) }

  # Builds an adjacency map { issue_id => [depends_on_issue_id, ...] }
  # for all local dependencies within a project. Used by ParseDependencies and
  # DetectCycle to avoid repeated full-table queries during batch syncs.
  def self.project_adjacency(project)
    where(issue_id: project.issues.select(:id))
      .where.not(depends_on_issue_id: nil)
      .pluck(:issue_id, :depends_on_issue_id)
      .group_by(&:first)
      .transform_values { |pairs| pairs.map(&:last) }
  end

  # Builds a global adjacency map across all local dependencies (all tenants).
  # Prefer account_adjacency for production use to avoid loading cross-tenant data.
  # Retained for testing and debugging purposes.
  def self.global_adjacency
    where.not(depends_on_issue_id: nil)
      .pluck(:issue_id, :depends_on_issue_id)
      .group_by(&:first)
      .transform_values { |pairs| pairs.map(&:last) }
  end

  # External deps whose target resolves to a tracked Issue in another
  # project of the given account, joined with that target row. Returns one
  # row per external dep, with `ext_project` and `ext_issue` available via
  # SQL aliases for downstream filtering. Targets outside the account
  # (project not synced into Paid) appear with NULL ext_project/ext_issue
  # since the join is a LEFT JOIN — callers decide how to treat the
  # unresolved case.
  #
  # Owner/repo are compared case-insensitively because
  # IssueDependency#normalize_external_ref downcases the dep side on
  # write, while Project.owner/repo preserve their original casing.
  EXTERNAL_RESOLUTION_JOIN_SQL = <<~SQL.squish.freeze
    LEFT JOIN projects ext_project
      ON ext_project.account_id = ? AND
         LOWER(ext_project.owner) = issue_dependencies.depends_on_owner AND
         LOWER(ext_project.repo) = issue_dependencies.depends_on_repo
    LEFT JOIN issues ext_issue
      ON ext_issue.project_id = ext_project.id AND
         ext_issue.github_number = issue_dependencies.depends_on_number
  SQL

  scope :external_resolved_for_account, ->(account_id) {
    where.not(depends_on_owner: nil)
      .joins(sanitize_sql_array([ EXTERNAL_RESOLUTION_JOIN_SQL, account_id ]))
  }

  # @spec DEPENDENCY-DECLARATIONS-011
  # A local PR is not resolved by Paid workflow state. Use the explicit join
  # alias so every query consumer can compose this canonical predicate without
  # relying on association-generated aliases.
  scope :blocking_local_prerequisites, -> {
    joins("INNER JOIN issues prerequisite_issues ON prerequisite_issues.id = issue_dependencies.depends_on_issue_id")
      .where(<<~SQL.squish, Issue::NON_BLOCKING_OPEN_DEPENDENCY_STATES)
        (issue_dependencies.declaration_milestone = 'implementation' AND NOT EXISTS (
          SELECT 1
          FROM pull_request_implementation_links implementation_links
          INNER JOIN issues implementation_prs
            ON implementation_prs.id = implementation_links.pull_request_id
          WHERE implementation_links.issue_id = prerequisite_issues.id
            AND implementation_links.evidence IN ('agent_run', 'github_development')
            AND implementation_prs.is_pull_request = TRUE
            AND implementation_prs.github_state = 'closed'
            AND implementation_prs.pr_review_phase = 'merged'
            AND implementation_prs.merged_commit_sha ~ '^[0-9a-fA-F]{40}$'
            AND implementation_prs.project_id = prerequisite_issues.project_id
            AND (issue_dependencies.declaration_scope IS NULL OR
              POSITION(issue_dependencies.declaration_scope IN implementation_prs.body) > 0)
        )) OR
        (issue_dependencies.declaration_milestone IS DISTINCT FROM 'implementation' AND
        prerequisite_issues.is_pull_request = TRUE AND
          (prerequisite_issues.github_state IS DISTINCT FROM 'closed' OR
           prerequisite_issues.pr_review_phase IS DISTINCT FROM 'merged')) OR
        (issue_dependencies.declaration_milestone IS DISTINCT FROM 'implementation' AND
        prerequisite_issues.is_pull_request = FALSE AND prerequisite_issues.github_state = 'open' AND
          prerequisite_issues.paid_state NOT IN (?))
      SQL
  }

  # External deps that should still block their dependent: target project
  # not synced into the account, target issue not yet synced, or target
  # is not resolved under the typed issue/PR prerequisite contract.
  scope :still_blocking_external_for_account, ->(account_id) {
    external_resolved_for_account(account_id)
      .where(
        "ext_project.id IS NULL OR ext_issue.id IS NULL OR " \
        "(issue_dependencies.declaration_milestone = 'implementation' AND NOT EXISTS (" \
        "SELECT 1 FROM pull_request_implementation_links implementation_links " \
        "INNER JOIN issues implementation_prs ON implementation_prs.id = implementation_links.pull_request_id " \
        "WHERE implementation_links.issue_id = ext_issue.id " \
        "AND implementation_links.evidence IN ('agent_run', 'github_development') " \
        "AND implementation_prs.is_pull_request = TRUE " \
        "AND implementation_prs.github_state = 'closed' " \
        "AND implementation_prs.pr_review_phase = 'merged' " \
        "AND implementation_prs.merged_commit_sha ~ '^[0-9a-fA-F]{40}$' " \
        "AND implementation_prs.project_id = ext_issue.project_id " \
        "AND (issue_dependencies.declaration_scope IS NULL OR POSITION(issue_dependencies.declaration_scope IN implementation_prs.body) > 0))) OR " \
        "(issue_dependencies.declaration_milestone = 'deployment' AND " \
        "(ext_issue.is_pull_request IS DISTINCT FROM TRUE OR ext_issue.deployed_at IS NULL)) OR " \
        "(issue_dependencies.declaration_milestone IS DISTINCT FROM 'implementation' AND " \
        "(ext_issue.is_pull_request = TRUE AND " \
        "(ext_issue.github_state IS DISTINCT FROM 'closed' OR ext_issue.pr_review_phase IS DISTINCT FROM 'merged')) OR " \
        "(ext_issue.is_pull_request = FALSE AND ext_issue.github_state = 'open' " \
        "AND ext_issue.paid_state NOT IN ('recommend_close', 'completed')) )"
      )
  }

  # Builds an adjacency map scoped to an account's projects.
  # Preferred over global_adjacency to avoid loading cross-tenant data.
  def self.account_adjacency(account)
    joins(issue: :project)
      .where(projects: { account_id: account.id })
      .where.not(depends_on_issue_id: nil)
      .excluding_parent_references
      .pluck(:issue_id, :depends_on_issue_id)
      .group_by(&:first)
      .transform_values { |pairs| pairs.map(&:last) }
  end

  def local?
    depends_on_issue_id.present? && depends_on_owner.blank?
  end

  def external?
    depends_on_issue_id.blank? &&
      depends_on_owner.present? && depends_on_repo.present? && depends_on_number.present?
  end

  def external_ref
    return unless external?

    "#{depends_on_owner}/#{depends_on_repo}##{depends_on_number}"
  end

  # True when this dependency should remain blocking until the target PR
  # has been marked deployed (not merely merged). Only meaningful for
  # local deps that resolve to a PR; for external deps we cannot observe
  # deployment state, so requires_deployment has no incremental effect
  # beyond the existing always-blocking external behaviour.
  def deployment_pending?
    return false unless requires_deployment?
    return false unless local?

    target = depends_on_issue
    return false unless target&.is_pull_request?
    return false if target.github_state == "open" # already blocking via the regular path

    target.deployed_at.nil?
  end

  private

  # @spec PARTIAL-CLOSEOUT-042
  def enqueue_partial_closeout_projection
    Issues::StalledCloseoutProjection.enqueue(issue&.project)
  end

  def not_self_referential
    return unless issue_id && depends_on_issue_id
    return unless issue_id == depends_on_issue_id

    errors.add(:depends_on_issue, "cannot be the same as the issue")
  end

  def must_have_local_or_external_ref
    return if depends_on_issue_id.present?
    return if depends_on_owner.present? && depends_on_repo.present? && depends_on_number.present?

    errors.add(:base, "must reference a local issue or an external issue (owner/repo#number)")
  end

  def local_and_external_mutually_exclusive
    return unless depends_on_issue_id.present? &&
                  (depends_on_owner.present? || depends_on_repo.present? || depends_on_number.present?)

    errors.add(:base, "cannot reference both a local issue and an external issue")
  end

  def local_dep_within_same_account
    return unless depends_on_issue_id.present? && depends_on_issue.present?
    return unless issue&.project && depends_on_issue.project

    return if issue.project.account_id == depends_on_issue.project.account_id

    errors.add(:depends_on_issue, "must belong to the same account")
  end

  # @spec DEPENDENCY-DECLARATIONS-008
  def does_not_create_blocking_cycle
    result = Issues::DependencyCycle.call(self)
    return unless result.cycle?

    Rails.logger.warn(
      message: "dependency_graph.cycle_rejected",
      account_id: issue.project.account_id,
      issue_id: issue_id,
      depends_on_issue_id: depends_on_issue_id,
      cycle_path: result.path,
      source: cycle_provenance || "direct_write"
    )
    errors.add(:depends_on_issue,
      "creates a blocking dependency cycle: #{cycle_path(result.path)} (source: #{cycle_provenance || 'direct_write'})")
  end

  def cycle_path(issue_ids)
    numbers = Issue.where(id: issue_ids).pluck(:id, :github_number).to_h
    issue_ids.map { |id| "##{numbers.fetch(id, id)}" }.join(" -> ")
  end

  def normalize_external_ref
    self.depends_on_owner = depends_on_owner.presence&.downcase
    self.depends_on_repo = depends_on_repo.presence&.downcase
    self.depends_on_number = depends_on_number.presence if depends_on_number.is_a?(String)
  end
end
