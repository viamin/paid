# frozen_string_literal: true

class ChatSession < ApplicationRecord
  has_many :chat_diagrams, dependent: :destroy
  include TenantScoped
  self.ignored_columns += [ "mode" ]

  STATUSES = %w[active idle closed archived].freeze
  CONTAINER_CAPABILITIES = %w[none pending provisioning ready failed stopped].freeze
  REQUESTABLE_CONTAINER_CAPABILITIES = %w[none pending].freeze
  CONTAINER_REQUESTED_CAPABILITIES = %w[pending provisioning ready failed stopped].freeze
  IDLE_TIMEOUT_DURATION = 30.minutes
  # Fallback pause window when a provider rate-limit error does not report a
  # reset time (AgentHarness::RateLimitError#reset_time is nil).
  RATE_LIMIT_DEFAULT_RESET = 5.minutes
  SIDEBAR_PREVIEW_LENGTH = 64

  CloneManifestEntry = Data.define(:project_id, :cloned_at, :path, :token_identity) do
    def self.coerce(entry)
      return entry if entry.is_a?(self)

      attrs = entry.to_h.stringify_keys
      new(
        project_id: attrs["project_id"]&.to_i,
        cloned_at: parse_time(attrs["cloned_at"]),
        path: attrs["path"],
        token_identity: attrs["token_identity"]
      )
    end

    def as_json(*)
      {
        "project_id" => project_id,
        "cloned_at" => cloned_at&.iso8601,
        "path" => path,
        "token_identity" => token_identity
      }
    end

    def self.parse_time(value)
      return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)
      return if value.blank?

      Time.iso8601(value.to_s)
    rescue ArgumentError
      Time.zone.parse(value.to_s)
    end
    private_class_method :parse_time
  end

  CLONE_MANIFEST_TYPED_KEYS = %w[project_id cloned_at path token_identity].freeze

  before_validation :set_external_id, on: :create
  before_create :generate_proxy_token
  after_create_commit :broadcast_sidebar_prepend
  after_update_commit :handle_container_capability_transition, if: :saved_change_to_container_capability?
  after_update_commit :broadcast_capability_state_refresh, if: :saved_change_to_clone_manifest?
  after_update_commit :broadcast_sidebar_refresh
  after_destroy_commit :broadcast_sidebar_remove

  belongs_to :project, optional: true
  belongs_to :clarifying_question_issue, class_name: "Issue", optional: true
  belongs_to :feature_intent, optional: true
  belongs_to :runner, -> { with_discarded }, optional: true
  belongs_to :provider, -> { with_discarded }, class_name: "Provider", foreign_key: :runner_id, optional: true
  belongs_to :created_by, class_name: "User", optional: true

  has_many :chat_turns, dependent: :destroy
  has_many :messages, class_name: "ChatMessage", dependent: :destroy
  has_many :token_usages, dependent: :destroy
  has_many :api_usage_attempts, dependent: :destroy
  has_many :change_intents, dependent: :nullify
  # Destroyed before clarifying_question_progresses: chat_investigations hold a
  # null:false FK onto the progress records, so the dependents must fall first.
  has_many :chat_investigations, dependent: :destroy
  has_many :clarifying_question_progresses, dependent: :destroy
  has_many :chat_session_projects, dependent: :destroy
  has_many :projects, through: :chat_session_projects

  validates :status, inclusion: { in: STATUSES }
  validates :container_capability, inclusion: { in: CONTAINER_CAPABILITIES }
  validates :external_id, uniqueness: true
  validate :runner_must_belong_to_same_account
  validate :project_must_belong_to_same_account
  validate :clarifying_question_issue_must_belong_to_project
  validate :feature_intent_must_belong_to_project

  def provider_id
    runner_id
  end

  def provider_id=(value)
    self.runner_id = value
  end

  def provider=(value)
    return self.runner = value if value.is_a?(Runner) || value.nil?

    super
  end

  scope :active, -> { where(status: "active") }
  # @spec CHAT-API-030
  scope :unstarted_untitled_personal, -> {
    where(started_at: nil, inbox_item_key: nil, clarifying_question_issue_id: nil, feature_intent_id: nil)
      .where.not(status: "archived")
      .where("NULLIF(BTRIM(title), '') IS NULL")
  }
  scope :visible, -> { where.not(status: "archived") }
  scope :archived_only, -> { where(status: "archived") }
  scope :idle_expired, -> { where(status: "active").where("idle_timeout_at < ?", Time.current) }
  scope :with_container, -> { where.not(container_capability: "none") }
  scope :awaiting_container, -> { where(container_capability: %w[pending provisioning]) }
  scope :rate_limited, -> { where.not(rate_limited_until: nil) }
  # Rate-limited sessions whose recovery window has elapsed and are therefore
  # due to have their last unanswered message automatically resent.
  # ChatSessions::AutoResumeRateLimitedSweepJob reactivates these.
  scope :rate_limited_due, ->(now = Time.current) { rate_limited.where(rate_limited_until: ..now) }
  # @spec CHAT-API-027
  scope :with_preview_content, lambda {
    preview_subquery = ChatMessage.where("chat_messages.chat_session_id = chat_sessions.id")
      .where.not(role: "system")
      .where.not(content: [ nil, "" ])
      .order(:created_at)
      .limit(1)
      .select(Arel.sql("LEFT(content, #{SIDEBAR_PREVIEW_LENGTH})"))
      .to_sql

    select("chat_sessions.*", "(#{preview_subquery}) AS preview_content")
  }

  def active?
    status == "active"
  end

  def archived?
    status == "archived"
  end

  def closed?
    status == "closed"
  end

  # @spec QUESTION-EXPLORATION-001
  # Closed and container-backed: close tears down the workspace, so messaging
  # cannot resume it — the transcript stays read-only until the workspace is
  # explicitly reopened (`ChatSessions::Reopen`), unlike an inline-only
  # session, which messaging transparently resumes.
  def closed_workspace_session?
    closed? && !inline_only?
  end

  def interactive_inbox_chat?
    inbox_item_key.present?
  end

  # @spec QUESTION-EXPLORATION-018 QUESTION-EXPLORATION-019
  # True for shared exploration conversations whose context is scoped to a
  # project: a standalone linked-issue chat or a feature conversation. These
  # broadcast on the project sidebar stream and require project exploration
  # access; personal chats stay account-scoped.
  def project_scoped_exploration?
    clarifying_question_issue.present? || feature_intent.present?
  end

  # @spec QUESTION-EXPLORATION-018
  # The Inbox issue this exploration conversation currently focuses on: the
  # linked standalone issue, or — for a feature conversation — the issue named
  # by the latest focus snapshot, falling back to the linked issue when the
  # focus is absent or names an issue outside the feature.
  def exploration_issue
    feature = feature_intent
    return clarifying_question_issue unless feature

    focus_issue_id = exploration_focus&.dig("issue_id")
    focus_issue = focused_feature_issue(feature, focus_issue_id) if focus_issue_id
    focus_issue || clarifying_question_issue
  end

  # @spec QUESTION-EXPLORATION-018
  # Focus snapshot written by every feature-conversation open: the focused
  # issue, its pending questions, the focusing actor, and the time.
  def exploration_focus
    focus = metadata["exploration_focus"] if metadata.is_a?(Hash)
    focus.is_a?(Hash) ? focus : nil
  end

  def focused_feature_issue(feature, issue_id)
    issues = feature.issues
    return issues.find_by(id: issue_id) unless issues.loaded?

    issues.find { |issue| issue.id.to_s == issue_id.to_s }
  end
  private :focused_feature_issue

  # @spec CHAT-API-019
  def llm_policy_projects
    Project.where(id: project_id).or(Project.where(id: chat_session_projects.select(:project_id))).to_a
  end

  # @spec CHAT-API-019, MODEL-POLICY-023
  def llm_policy_project
    classification_order = %w[open internal confidential restricted]
    llm_policy_projects.max_by { |project| classification_order.index(project.data_classification) || 0 }
  end

  def inline_only?
    container_capability == "none"
  end

  def container_pending?
    container_capability == "pending"
  end

  def container_provisioning?
    container_capability == "provisioning"
  end

  def container_ready?
    container_capability == "ready"
  end

  def container_failed?
    container_capability == "failed"
  end

  def container_stopped?
    container_capability == "stopped"
  end

  # True while this session is paused waiting on a runner rate limit to clear
  # (CHAT-API-017). Distinct from +status+, which stays "active" — the
  # session itself is fine, only sending is blocked.
  def rate_limited?
    rate_limited_until.present? && rate_limited_until > Time.current
  end

  # @param reset_at [Time, nil] When the rate limit is expected to clear.
  #   Defaults to RATE_LIMIT_DEFAULT_RESET when the provider did not report one.
  def mark_rate_limited!(reset_at: nil)
    update!(rate_limited_until: reset_at || RATE_LIMIT_DEFAULT_RESET.from_now)
  end

  def clear_rate_limit!
    update!(rate_limited_until: nil)
  end

  # Account-level opt-out for CHAT-API-017 auto-resume. Defaults to enabled
  # when the account has no explicit tenant setting.
  def auto_resume_rate_limited?
    account.tenant_setting&.chat_auto_resume_rate_limited != false
  end

  def request_container_provision!
    with_lock do
      reload
      return false unless container_capability.in?(%w[none stopped])

      update!(
        container_capability: "pending",
        container_requested_at: Time.current,
        container_ready_at: nil
      )
    end

    true
  end

  def clone_manifest
    Array(self[:clone_manifest]).map { |entry| CloneManifestEntry.coerce(entry) }
  end

  def clone_manifest=(entries)
    self[:clone_manifest] = Array(entries).map do |entry|
      typed_entry = CloneManifestEntry.coerce(entry)
      next typed_entry.as_json unless entry.respond_to?(:to_h)

      entry.to_h.stringify_keys.slice(*CLONE_MANIFEST_TYPED_KEYS).merge(typed_entry.as_json)
        .merge(entry.to_h.stringify_keys.except(*CLONE_MANIFEST_TYPED_KEYS))
    end
  end

  def append_clone_manifest_entry(project_id:, cloned_at:, path:, token_identity:, **attributes)
    entry = CloneManifestEntry.new(
      project_id: project_id,
      cloned_at: cloned_at,
      path: path,
      token_identity: token_identity
    )
    self.clone_manifest = clone_manifest_entries.reject { |existing| existing[:project_id].to_i == entry.project_id } + [
      entry.as_json.merge(attributes.stringify_keys.compact)
    ]
    entry
  end

  def remove_clone_manifest_entry(project_id:)
    removed, remaining = clone_manifest.partition { |entry| entry.project_id == project_id }
    self.clone_manifest = remaining
    removed
  end

  def replace_clone_manifest_entry(project_id:, attributes:)
    self.clone_manifest = clone_manifest_entries.map do |entry|
      next entry unless entry[:project_id].to_i == project_id.to_i

      entry.merge(attributes.stringify_keys)
    end
  end

  def clone_manifest_entries
    Array(self[:clone_manifest]).filter_map do |entry|
      entry.respond_to?(:as_json) ? entry.as_json.with_indifferent_access : nil
    end
  end

  def sidebar_list_target(status: self.status)
    status == "archived" ? "chat_sessions_list_archived" : "chat_sessions_list_active"
  end

  def sidebar_empty_state_target(status: self.status)
    "#{sidebar_list_target(status: status)}_empty_state"
  end

  def generate_title_from_content!
    start!
  end

  # @spec CHAT-API-030
  def start!
    return self if started_at.present? && title.present?

    first_user_message = messages.where(role: "user").order(:created_at).first
    return self unless first_user_message&.content.present?

    update_columns(
      started_at: started_at || Time.current,
      title: title.presence || first_user_message.content.to_s.tr("\n", " ").truncate(80)
    )
    self
  end

  def ensure_proxy_token!
    return proxy_token if proxy_token.present?

    token = SecureRandom.hex(32)
    updated_rows = self.class.where(id: id, proxy_token: nil).update_all(proxy_token: token)

    if updated_rows == 1
      self.proxy_token = token
    else
      reload
    end

    proxy_token
  end

  def total_tokens_input
    token_usages.sum(:input_tokens)
  end

  def total_tokens_output
    token_usages.sum(:output_tokens)
  end

  def total_tokens
    token_usages.sum(Arel.sql("input_tokens + output_tokens"))
  end

  def estimated_cost_cents
    token_usages.sum(:cost_cents)
  end

  def page_context
    return {} unless metadata.is_a?(Hash)

    context = metadata["page_context"]
    context.is_a?(Hash) ? context : {}
  end

  # @spec ONBOARD-CHAT-016
  def onboarding_starter_questions?
    metadata.is_a?(Hash) && metadata["onboarding"] == true &&
      !account.onboarding_completed? && !archived? && messages.where(role: "user").none?
  end

  private

  def set_external_id
    self.external_id ||= SecureRandom.uuid
  end

  def generate_proxy_token
    self.proxy_token ||= SecureRandom.hex(32)
  end

  def runner_must_belong_to_same_account
    return unless runner && account

    runner_account_id = runner.user&.account_id
    return if runner_account_id == account_id

    errors.add(:runner, "must belong to the same account")
  end

  def project_must_belong_to_same_account
    return unless project && account

    return if project.account_id == account_id

    errors.add(:project, "must belong to the same account")
  end

  def clarifying_question_issue_must_belong_to_project
    return unless clarifying_question_issue
    return if project && clarifying_question_issue.project_id == project_id

    errors.add(:clarifying_question_issue, "must belong to the chat project")
  end

  def feature_intent_must_belong_to_project
    return unless feature_intent
    return if project && feature_intent.project_id == project_id

    errors.add(:feature_intent, "must belong to the chat project")
  end

  def broadcast_sidebar_prepend
    Turbo::StreamsChannel.broadcast_remove_to(
      sidebar_broadcast_stream,
      target: sidebar_empty_state_target
    )
    Turbo::StreamsChannel.broadcast_prepend_to(
      sidebar_broadcast_stream,
      target: sidebar_list_target,
      partial: "chat_sessions/session_card",
      locals: { chat_session: self }
    )
  end

  # @spec CHAT-API-029
  def broadcast_sidebar_refresh
    if saved_change_to_status? && (status_before_last_save == "archived") != archived?
      Turbo::StreamsChannel.broadcast_remove_to(
        sidebar_broadcast_stream,
        target: ActionView::RecordIdentifier.dom_id(self)
      )
      broadcast_sidebar_append_empty_state(status: status_before_last_save)
    end

    broadcast_sidebar_prepend
  end

  def broadcast_sidebar_remove
    Turbo::StreamsChannel.broadcast_remove_to(
      sidebar_broadcast_stream,
      target: ActionView::RecordIdentifier.dom_id(self)
    )
    broadcast_sidebar_append_empty_state(status: status)
  end

  def broadcast_sidebar_append_empty_state(status:)
    return if project_scoped_exploration?
    return unless self.class.where(account_id: account_id).public_send(status == "archived" ? :archived_only : :visible).none?

    Turbo::StreamsChannel.broadcast_append_to(
      sidebar_broadcast_stream,
      target: sidebar_list_target(status: status),
      partial: "chat_sessions/sidebar_empty_state",
      locals: { archived_view: status == "archived" }
    )
  end

  def sidebar_broadcast_stream
    # @spec QUESTION-EXPLORATION-007
    project_scoped_exploration? ? [ project, :chat_sessions ] : [ account, :chat_sessions ]
  end

  def handle_container_capability_transition
    from, to = saved_change_to_container_capability
    ChatSessions::HandleCapabilityTransition.call(chat_session: self, from:, to:)
  end

  def broadcast_capability_state_refresh
    ChatSessions::BroadcastCapabilityState.call(chat_session: self)
  end
end
