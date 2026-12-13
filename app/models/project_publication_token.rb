# frozen_string_literal: true

# A bearer credential for one project's GitHub publication boundary. The
# repository snapshot deliberately does not follow later project retargeting.
# @spec PROJECT-PUBLICATION-001 PROJECT-PUBLICATION-002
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
        repository_full_name: project.full_name,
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

  def rotate!(name: self.name, expires_at: self.expires_at)
    raise ArgumentError, "expires_at must be in the future" if expires_at.present? && expires_at <= Time.current

    transaction do
      revoke!
      self.class.create_for!(project:, created_by:, name:, scopes:, expires_at:)
    end
  end

  private

  def account_matches_project
    errors.add(:project, "must belong to the same account") if project && project.account_id != account_id
  end

  def creator_belongs_to_account
    errors.add(:created_by, "must belong to the same account") if created_by && created_by.account_id != account_id
  end

  def repository_matches_project_at_issuance
    errors.add(:repository_full_name, "must match the project's configured repository") if project && repository_full_name != project.full_name
  end

  def scopes_are_supported
    return if scopes.blank?
    return errors.add(:scopes, "must be an array") unless scopes.is_a?(Array)

    errors.add(:scopes, "must contain only publication scopes") unless scopes.all? { |scope| SCOPES.include?(scope) }
  end
end
