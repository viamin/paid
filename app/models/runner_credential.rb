# frozen_string_literal: true

class RunnerCredential < ApplicationRecord
  has_logidze
  AUTH_KINDS = %w[oauth_token api_key signing_token].freeze
  RUNNER_LOGIN_ORIGIN = "runner_login"
  RUNNER_LOGIN_SOURCES = %w[browser_completed_login device_code_login].freeze

  belongs_to :account
  belongs_to :created_by, class_name: "User", optional: true
  has_many :login_sessions, dependent: :nullify

  encrypts :token

  validates :name, presence: true, uniqueness: { scope: %i[account_id runner_key] }
  validates :runner_key, presence: true
  validates :runner_key, inclusion: { in: ->(_) { supported_runner_keys }, message: "is not supported" },
    allow_blank: true, if: -> { new_record? || will_save_change_to_runner_key? }
  validates :auth_kind, presence: true, inclusion: { in: AUTH_KINDS }
  validates :token, presence: true
  validate :created_by_belongs_to_same_account, if: -> { created_by.present? }

  scope :active, -> {
    where(revoked_at: nil)
      .where("long_lived = true OR expires_at IS NULL OR expires_at > ?", Time.current)
  }
  scope :revoked, -> { where.not(revoked_at: nil) }
  scope :for_runner, ->(runner_key) { where(runner_key: runner_key.to_s) }
  scope :long_lived, -> { where(long_lived: true) }
  scope :from_runner_login, -> {
    legacy_logins = LoginSession.where(status: "completed")
      .where("login_sessions.account_id = runner_credentials.account_id").select(:runner_credential_id)
    oauth = where(auth_kind: "oauth_token")
    oauth
      .where("metadata ->> 'origin' = ? OR metadata ->> 'source' IN (?)", RUNNER_LOGIN_ORIGIN, RUNNER_LOGIN_SOURCES)
      .or(oauth.where("metadata ->> 'origin' IS NULL").where(id: legacy_logins))
  }
  scope :setup_tokens, -> { where.not(id: from_runner_login) }

  def active?
    revoked_at.nil? && (long_lived? || expires_at.nil? || expires_at > Time.current)
  end

  def revoked?
    revoked_at.present?
  end

  def expired?
    !revoked? && !long_lived? && expires_at.present? && expires_at <= Time.current
  end

  def revoke!
    update_columns(revoked_at: Time.current)
  end

  def self.supported_runner_keys
    RunnerSupport.supported_runner_keys
  end

  def display_name
    Runner.display_name_for(runner_key)
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-004
  def expiry_label
    return "long-lived" if long_lived? || expires_at.nil?

    "expires #{I18n.l(expires_at, format: :long)}"
  end

  private

  def created_by_belongs_to_same_account
    return if created_by.account_id == account_id

    errors.add(:created_by, "must belong to the same account")
  end
end
