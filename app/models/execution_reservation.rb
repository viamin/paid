# frozen_string_literal: true

# @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
class ExecutionReservation < ApplicationRecord
  KINDS = %w[agent_run review_dependency_image].freeze
  CAPACITY_CLASSES = %w[control_plane interactive background].freeze
  STATES = %w[requested waiting admitted running cleanup_pending released expired cancelled].freeze
  TERMINAL_STATES = %w[released expired cancelled].freeze
  UNSTARTED_STATES = %w[requested waiting admitted].freeze
  LIVE_STATES = (STATES - TERMINAL_STATES).freeze
  TRANSITIONS = {
    "requested" => %w[waiting expired cancelled],
    "waiting" => %w[requested admitted expired cancelled],
    "admitted" => %w[requested running cleanup_pending expired cancelled],
    "running" => %w[cleanup_pending released expired cancelled],
    "cleanup_pending" => %w[released expired cancelled]
  }.freeze
  RESOURCE_FIELDS = %i[cpu_quota memory_bytes disk_bytes concurrency_units pids_limit execution_timeout_seconds].freeze
  PUBLIC_STATUS_FIELDS = (%w[public_id kind state account_id project_id user_id source_identity
    capacity_class profile_name profile_version generation priority container_host requested_at
    request_expires_at admitted_at started_at execution_deadline_at completed_at cleanup_verified_at
    defer_reason] + RESOURCE_FIELDS.map(&:to_s)).freeze

  belongs_to :account
  belongs_to :project
  belongs_to :user, optional: true
  belongs_to :agent_run, optional: true
  belongs_to :review_dependency_build, optional: true

  attr_readonly :account_id, :project_id, :user_id, :agent_run_id, :review_dependency_build_id,
    :public_id, :permit_nonce, :kind, :capacity_class, :profile_name, :profile_version,
    :generation, :container_host, :source_identity, :idempotency_key, :requested_at,
    :request_expires_at, *RESOURCE_FIELDS

  validates :kind, inclusion: { in: KINDS }
  validates :capacity_class, inclusion: { in: CAPACITY_CLASSES }
  validates :state, inclusion: { in: STATES }
  validates :profile_name, :container_host, :source_identity, :idempotency_key,
    :requested_at, :request_expires_at, presence: true
  validates :user, presence: true, on: :create
  validates :idempotency_key, uniqueness: { scope: :account_id }
  validates(*RESOURCE_FIELDS, :profile_version, :generation, numericality: { only_integer: true, greater_than: 0 })
  validates :priority, numericality: { only_integer: true }
  validate :typed_owner
  validate :matching_tenant
  validate :finite_request_window
  validate :execution_clock
  validate :terminal_evidence
  validate :state_transition
  before_destroy :retain_history

  scope :live, -> { where(state: LIVE_STATES) }
  scope :unstarted, -> { where(state: UNSTARTED_STATES, started_at: nil) }
  scope :promised, -> { where(state: "waiting") }

  def execution_owner
    kind == "agent_run" ? agent_run : review_dependency_build if KINDS.include?(kind)
  end

  def requested_resources
    { cpu_quota: cpu_quota, memory_bytes: memory_bytes, disk_bytes: disk_bytes }
  end

  def public_status
    attributes.slice(*PUBLIC_STATUS_FIELDS).symbolize_keys
  end

  def terminal?
    TERMINAL_STATES.include?(state)
  end

  def request_expired?(now: Time.current)
    UNSTARTED_STATES.include?(state) && started_at.nil? && request_expires_at.present? && request_expires_at <= now
  end

  private

  def typed_owner
    valid = case kind
    when "agent_run" then agent_run&.persisted? && review_dependency_build_id.nil? && review_dependency_build.nil?
    when "review_dependency_image" then review_dependency_build&.persisted? && agent_run_id.nil? && agent_run.nil?
    end
    errors.add(:base, "requires exactly the typed execution owner") unless valid
  end

  def matching_tenant
    errors.add(:project, "must belong to the account") if project && project.account_id != account_id
    errors.add(:user, "must belong to the account") if user && user.account_id != account_id
    owner = execution_owner
    errors.add(:base, "execution owner must belong to the project") if owner && owner.project_id != project_id
    if review_dependency_build && review_dependency_build.account_id != account_id
      errors.add(:review_dependency_build, "must belong to the account")
    end
  end

  def finite_request_window
    return unless requested_at && request_expires_at

    errors.add(:request_expires_at, "must follow the request time") unless request_expires_at > requested_at
    if kind == "review_dependency_image" && request_expires_at > requested_at + 1.hour
      errors.add(:request_expires_at, "must be within the one-hour image queue bound")
    end
  end

  def execution_clock
    if state == "running" && (started_at.nil? || execution_deadline_at.nil? || execution_deadline_at <= started_at)
      errors.add(:execution_deadline_at, "must bound a running execution")
    end
    %w[started_at execution_deadline_at].each do |field|
      if persisted? && will_save_change_to_attribute?(field) && attribute_in_database(field).present?
        errors.add(field, "cannot renew an execution clock")
      end
    end
  end

  def terminal_evidence
    return unless terminal?

    errors.add(:completed_at, "is required when settled") unless completed_at
    if (state == "released" || started_at.present? || state_in_database == "cleanup_pending") && cleanup_verified_at.nil?
      errors.add(:cleanup_verified_at, "is required before releasing execution ownership")
    end
  end

  def state_transition
    if new_record?
      errors.add(:state, "must begin as an unreserved request") unless state == "requested"
    elsif will_save_change_to_state? && !TRANSITIONS.fetch(state_in_database, []).include?(state)
      errors.add(:state, "cannot move from #{state_in_database} to #{state}")
    end
  end

  def retain_history
    errors.add(:base, "Cancel or reconcile the execution; admission history must be retained")
    throw :abort
  end
end
