# frozen_string_literal: true

class Notification < ApplicationRecord
  # @spec PARTIAL-CLOSEOUT-072
  PREREQUISITE_RELEASE_REASONS = %w[
    reconciled_attribution reconciled_evidence external_prerequisite
    facet_confidence_evaluation owner_requirement_withdrawn
  ].freeze

  belongs_to :account
  belongs_to :user, optional: true
  belongs_to :subject, polymorphic: true, optional: true

  NAV_SECTIONS = %w[dashboard projects agent_runs providers runners].freeze

  enum :severity, { info: 0, warning: 1, error: 2 }, validate: true

  validates :source, presence: true
  validates :title, presence: true
  validates :nav_section, inclusion: { in: NAV_SECTIONS }, allow_nil: true
  validate :action_url_is_safe, if: -> { action_url.present? }
  validate :blocking_requires_error_severity
  validate :owner_withdrawal_is_audited

  after_commit :bump_inbox_cache_version, if: :saved_change_to_action_required_membership?
  after_commit :enqueue_partial_closeout_projection, on: [ :create, :update, :destroy ],
    if: :partial_closeout_projection_input?
  # When prerequisite reconciliation resolves a partial-closeout human
  # prerequisite notification, the auto-pick eligibility block in
  # {Automation::Strategies::AutoPick::DefaultCandidateSource#partial_closeout_prerequisite_block_issue_ids}
  # lifts for the parent issue (#4119). Mirror the dependency-resolved eager
  # re-enqueue ({Issue#enqueue_newly_unblocked_dependents}) so the parent
  # picks up through the same path every other freshly-unblocked issue uses,
  # instead of waiting out the periodic eligibility sweep. Dismissal and
  # generic resolution do not stamp the reconciliation release marker.
  after_update_commit :enqueue_partial_closeout_subject_on_release,
    if: :partial_closeout_prerequisite_released?

  scope :unread, -> { where(read_at: nil) }
  scope :undismissed, -> { where(dismissed_at: nil) }
  scope :unresolved, -> { where(resolved_at: nil) }
  scope :active, -> { undismissed.unresolved }
  scope :blocking, -> { where(blocking: true) }
  scope :visible, -> { undismissed }
  # @spec NOTIFICATION-SEVERITY-004
  scope :badging, -> { active.unread.where(severity: %i[warning error]) }
  scope :for_nav_section, ->(section) { where(nav_section: section) }
  scope :recent, -> { order(created_at: :desc) }

  # resolved_project dereferences subject.project for every subject that is
  # not itself a Project, so batch those associations by subject class before
  # counting or rendering a set of notifications — otherwise each row costs an
  # extra project lookup. Subjects must already be loaded (includes(:subject)).
  def self.preload_resolved_projects(notifications)
    subjects_by_class = notifications.filter_map(&:subject).group_by(&:class)
    preload_code_scanning_attempt_projects(subjects_by_class.delete(CodeScanningRemediationAttempt) || [])

    subjects_by_class.each do |klass, subjects|
      next unless klass.reflect_on_association(:project)

      ActiveRecord::Associations::Preloader.new(records: subjects, associations: :project).call
    end
  end

  def self.preload_code_scanning_attempt_projects(attempts)
    ActiveRecord::Associations::Preloader.new(records: attempts, associations: { issue: :project }).call
  end

  # @spec AGENT-RETRY-020
  def agent_run_recovery?
    subject_type == "AgentRun" &&
      source.in?([ AgentRuns::AdmissionInbox::SOURCE, PartialCloseouts::SourceClosureRecoveryInbox::SOURCE ])
  end

  def active?
    dismissed_at.nil? && resolved_at.nil?
  end

  # Blocking notifications route to /inbox/action_required:<id>, which the
  # inbox queue only renders for entries with a project (it drives the
  # project badge, scoping, and detail view). Subjects that are already a
  # Project resolve to themselves; everything else resolves via its own
  # `project` association if it has one. Account-level or project-less
  # subjects (or a nil subject) resolve to nil, and callers must treat that
  # as "cannot be surfaced in the inbox".
  def resolved_project
    return subject if subject.is_a?(Project)

    subject.project if subject.respond_to?(:project)
  end

  private

  def enqueue_partial_closeout_projection
    project = resolved_project
    Issues::StalledCloseoutProjection.enqueue(project) if project
  end

  def partial_closeout_projection_input?
    source == PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE && subject.is_a?(Issue)
  end

  # @spec NOTIFICATION-SEVERITY-007
  def blocking_requires_error_severity
    return unless blocking?
    return if error?

    errors.add(:blocking, "requires error severity")
  end

  def saved_change_to_action_required_membership?
    return action_required? if previously_new_record?

    action_required_before_last_save? != action_required?
  end

  def action_required_before_last_save?
    ActiveModel::Type::Boolean.new.cast(attribute_before_last_save("blocking")) &&
      attribute_before_last_save("dismissed_at").nil? &&
      attribute_before_last_save("resolved_at").nil?
  end

  def action_required?
    blocking? && active?
  end

  def bump_inbox_cache_version
    Dashboard::CacheVersion.bump(account, scope: Dashboard::CacheVersion::INBOX_SCOPE)
  end

  def partial_closeout_prerequisite_released? # @spec PARTIAL-CLOSEOUT-041
    return false unless source == PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE
    return false unless subject.is_a?(Issue)

    return false unless resolved_at.present? && metadata["released_by"].in?(PREREQUISITE_RELEASE_REASONS)

    resolved_now = saved_change_to_resolved_at? && attribute_before_last_save("resolved_at").nil?
    previous_reason = attribute_before_last_save("metadata").to_h["released_by"]
    resolved_now || (saved_change_to_metadata? && !previous_reason.in?(PREREQUISITE_RELEASE_REASONS))
  end

  def enqueue_partial_closeout_subject_on_release
    issue = subject
    project = issue.project
    return unless project&.auto_pick_enabled?
    return unless issue.github_state == "open"
    return unless Issue.ready_for_work(project).where(id: issue.id).exists?

    Rails.logger.info(
      message: "enqueue_eligible.partial_closeout_prerequisite_released",
      notification_id: id,
      issue_id: issue.id,
      issue_number: issue.github_number,
      project_id: project.id
    )

    Issues::EnqueueEligible.call(issue, project: project, skip_project_gate: true)
  rescue => e
    Rails.logger.error(
      message: "enqueue_eligible.partial_closeout_prerequisite_release_failed",
      notification_id: id,
      issue_id: subject_id,
      error: e.message
    )
  end

  # @spec PARTIAL-CLOSEOUT-072
  def owner_withdrawal_is_audited
    return unless resolved_at.present? && metadata["released_by"] == "owner_requirement_withdrawn"
    return unless new_record? || will_save_change_to_metadata? || will_save_change_to_resolved_at?

    errors.add(:metadata, "requires an owner audit bound to every withdrawn occurrence") unless valid_owner_withdrawal_audit?
  end

  def valid_owner_withdrawal_audit?
    decision = metadata["owner_decision"]
    return false unless persisted? && subject.is_a?(Issue) && decision.is_a?(Hash) && decision["reason"].is_a?(String) && decision["reason"].strip.present?
    return false unless metadata["prerequisites"] == []

    audit_id = Integer(decision["audit_event_id"].to_s, exception: false)
    audit = account.account_activity_events.find_by(id: audit_id, action: "issue.updated",
      subject_type: "Issue", subject_id:)
    return false unless audit&.actor_id == decision["actor_id"] && audit&.actor
    return false unless audit.actor.account_id == account_id && subject.project.effective_owner&.id == audit.actor_id &&
      ProjectPolicy.new(audit.actor, subject.project).update?

    previous = Array(metadata_in_database.to_h["prerequisites"])
    identities = previous.filter_map { |item| item["identity"] if item.is_a?(Hash) }.sort
    identities.one? && previous.one? &&
      audit.metadata["notification_id"] == id && audit.metadata["decision"] == "owner_requirement_withdrawn" &&
      audit.metadata["prerequisite_identities"] == identities && audit.metadata["withdrawn_identity"] == identities.sole &&
      audit.metadata["reason"] == decision["reason"] &&
      audit.metadata["intent_revision"] == decision["intent_revision"] &&
      decision["intent_revision"] == PartialCloseouts::Assessment.intent_revision_for(subject)
  end

  def action_url_is_safe
    return if action_url == "/"
    return if action_url.match?(%r{\A(/[^/]|https?://)})

    errors.add(:action_url, "must be a path or HTTP(S) URL")
  end
end
