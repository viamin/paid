# frozen_string_literal: true

# A bearer credential for one project's GitHub publication boundary, bound at
# issuance to the project's publication-target repository snapshot. The
# snapshot deliberately does not follow later project retargeting, and
# issuance is refused while the project targets an upstream repository where
# Paid holds no trusted publication authority.
# @spec PROJECT-PUBLICATION-001 PROJECT-PUBLICATION-002 PROJECT-PUBLICATION-005
class ProjectPublicationToken < ApplicationRecord
  TOKEN_PREFIX = "paid_pub_"
  SECRET_BYTES = 32
  SCOPES = %w[issues pull_requests].freeze

  attr_accessor :plaintext_token

  belongs_to :account
  belongs_to :project
  belongs_to :created_by, class_name: "User", optional: true

  attr_readonly :public_id, :token_digest, :repository_full_name, :account_id, :project_id

  validates :name, presence: true, length: { maximum: 120 }
  validates :public_id, :token_digest, :repository_full_name, presence: true
  validates :public_id, :token_digest, uniqueness: true
  validates :scopes, presence: true
  validates :created_by, presence: true, on: :create
  validate :account_matches_project
  validate :creator_belongs_to_account
  validate :expires_at_is_in_the_future, on: :create
  validate :project_not_in_upstream_mode, on: :create
  validate :repository_matches_project_at_issuance, on: :create
  validate :scopes_are_supported

  scope :active, -> { where(revoked_at: nil).where("expires_at IS NULL OR expires_at > ?", Time.current) }

  class << self
    def build_for(project:, created_by:, name:, scopes:, expires_at: nil)
      plaintext = generate_plaintext
      new(
        account: project.account,
        project:,
        created_by:,
        name:,
        scopes: Array(scopes).map(&:to_s).uniq.sort,
        expires_at:,
        public_id: SecureRandom.uuid,
        repository_full_name: project.pr_target_repository,
        token_digest: digest(plaintext)
      ).tap { |token| token.plaintext_token = plaintext }
    end

    def create_for!(...) = build_for(...).tap(&:save!)

    # @spec POSTGRESQL-PERSISTENCE-001 PROJECT-PUBLICATION-002
    def resolve(plaintext)
      return nil unless plaintext.is_a?(String) && plaintext.start_with?(TOKEN_PREFIX)

      TenantContext.with_system_access do
        token = active.includes(:account, :project).find_by(token_digest: digest(plaintext))
        token if token&.active?
      end
    end

    def digest(plaintext) = Digest::SHA256.base64digest(plaintext.to_s)

    def generate_plaintext = "#{TOKEN_PREFIX}#{SecureRandom.urlsafe_base64(SECRET_BYTES)}"
  end

  def active? = !revoked? && !expired?
  def expired? = expires_at.present? && expires_at <= Time.current
  def revoked? = revoked_at.present?
  def allows?(scope) = active? && Array(scopes).include?(scope.to_s)
  def revoke! = update!(revoked_at: Time.current)

  # The replacement is attributed to the rotating actor so audit history can
  # distinguish the original issuer from the operator performing the rotation.
  # The credential row is locked for the rotation, so the guard re-reads the
  # committed state: a rotation that overlaps another one sees the revocation
  # that rotation made and is refused instead of minting a second replacement.
  # @spec PROJECT-PUBLICATION-003 PROJECT-PUBLICATION-007
  def rotate!(name: self.name, expires_at: self.expires_at, created_by: self.created_by)
    with_lock do
      assert_rotatable!(expires_at)
      revoke!
      self.class.create_for!(project:, created_by:, name:, scopes:, expires_at:)
    end
  end

  private

  # Revocation is a deliberate operator decision, so rotation never restores
  # authority the operator already withdrew; re-issuance goes through
  # creation instead.
  def assert_rotatable!(expires_at)
    raise ArgumentError, "cannot rotate a revoked token" if revoked?
    raise ArgumentError, "expires_at must be in the future" if expires_at.present? && expires_at <= Time.current
  end

  def account_matches_project
    errors.add(:project, "must belong to the same account") if project && project.account_id != account_id
  end

  def creator_belongs_to_account
    errors.add(:created_by, "must belong to the same account") if created_by && created_by.account_id != account_id
  end

  # @spec PROJECT-PUBLICATION-006
  def expires_at_is_in_the_future
    return if expires_at.blank? || expires_at > Time.current

    errors.add(:expires_at, "must be in the future")
  end

  # Paid has no trusted write access to a project's upstream repository, so a
  # publication token must never span that authority.
  # @spec PROJECT-PUBLICATION-005
  def project_not_in_upstream_mode
    return unless project&.upstream_pr_target?

    errors.add(:project, "cannot be issued publication tokens while PRs target the upstream repository")
  end

  def repository_matches_project_at_issuance
    errors.add(:repository_full_name, "must match the project's configured repository") if project && repository_full_name != project.pr_target_repository
  end

  def scopes_are_supported
    return if scopes.blank?
    return errors.add(:scopes, "must be an array") unless scopes.is_a?(Array)

    errors.add(:scopes, "must contain only publication scopes") unless scopes.all? { |scope| SCOPES.include?(scope) }
  end
end
