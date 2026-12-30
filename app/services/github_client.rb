# frozen_string_literal: true

require "delegate"
require "octokit"
require "digest"
require "faraday/retry"
require "faraday/http_cache"
require "net/http"
require "timeout"
require "uri"

# GitHub API client wrapper with error handling and rate limit awareness.
#
# @example Basic usage
#   client = GithubClient.new(token: "ghp_...")
#   user = client.validate_token
#   repo = client.repository("owner/repo")
#
# @example From a GithubToken record
#   client = github_token.client
#   issues = client.issues("owner/repo", labels: "bug")
#
class GithubClient
  IMPLEMENTATION_SHA256 = Digest::SHA256.file(__FILE__).hexdigest.freeze
  DEFAULT_CHECK_RUNS_PER_PAGE = 100
  DEFAULT_CHECK_RUNS_MAX_PAGES = 10
  PULL_REQUEST_REVIEWS_MAX_PAGES = 10
  WORKFLOW_RUNS_PER_PAGE = 100
  OPTIONAL_SCREENSHOT_WORKFLOW_PATHS = %w[
    .github/workflows/pr-screenshots.yml
    .github/workflows/pr-screenshots-publish.yml
  ].freeze
  private_constant :OPTIONAL_SCREENSHOT_WORKFLOW_PATHS
  RETRY_MAX = 3
  RETRY_INTERVAL = 0.5
  RETRY_INTERVAL_RANDOMNESS = 0.5
  RETRY_BACKOFF_FACTOR = 2
  ACTIONS_LOG_OPEN_TIMEOUT = 5
  ACTIONS_LOG_READ_TIMEOUT = 15
  ACTIONS_LOG_TOTAL_TIMEOUT = 30
  MAX_ACTIONS_LOG_BYTES = 5.megabytes
  MAX_ACTIONS_ARTIFACT_BYTES = 32.megabytes
  ACTIONS_LOG_BLOB_HOST_SUFFIX = ".blob.core.windows.net"
  # Artifact archives are served by GitHub-owned download hosts: the storage
  # backend suffix above or GitHub's own object front. Every other target
  # stays fail-closed.
  ACTIONS_ARTIFACT_DOWNLOAD_HOSTS = %w[objects.githubusercontent.com].freeze
  REVIEW_THREAD_MAX_PAGES = 10
  REVIEW_THREAD_MAX_COMMENTS = 1_000
  REVIEW_THREAD_MAX_BYTES = 2.megabytes

  # Base error for all GitHub client errors
  class Error < StandardError; end

  # Raised when authentication fails (401)
  class AuthenticationError < Error
    def initialize(msg = "Invalid or expired GitHub token")
      super
    end
  end

  # Raised when a resource is not found (404)
  class NotFoundError < Error
    def initialize(msg = "Resource not found")
      super
    end
  end

  # Raised when rate limit is exceeded (403 with rate limit header)
  class RateLimitError < Error
    attr_reader :reset_at

    def initialize(reset_at = nil)
      @reset_at = reset_at
      msg = "GitHub API rate limit exceeded"
      msg += ". Resets at #{reset_at}" if reset_at
      super(msg)
    end
  end

  # Raised for other API errors
  class ApiError < Error
    attr_reader :status

    def initialize(message, status: nil)
      @status = status
      super(message)
    end
  end

  # Raised when a provider redirect target is outside the approved download
  # boundary. It names a transport policy rejection, not a provider outage.
  class RedirectNotApprovedError < ApiError
    attr_reader :resource

    def initialize(message, resource:)
      @resource = resource
      super(message)
    end
  end

  # Raised when GitHub cannot provide a complete tree listing for an exact path lookup.
  class IncompleteTreeError < Error; end

  class IncompleteReviewsError < Error; end
  class IncompleteComparisonError < Error; end
  class ComparisonMovedError < IncompleteComparisonError; end

  COMPARE_FILE_LIMIT = 300
  COMPARISON_FILE_STATUSES = %w[added removed modified renamed copied changed unchanged].freeze

  # Project credentials can be backed by a shared token client, so comment
  # policy belongs in a project-scoped decorator rather than on that shared
  # instance. All other GitHub operations, including PR body updates, pass
  # through unchanged.
  class CommentSuppressing < SimpleDelegator
    # @spec QUIET-MODE-002
    def add_comment(...) = nil

    # @spec QUIET-MODE-002
    def update_comment(...) = nil

    # @spec QUIET-MODE-002
    def create_pull_request_comment_reply(...) = nil
  end

  # Explicit no-op result for a label write suppressed by project policy
  # (Labels::WritePolicy). Callers that report mutation outcomes — audit
  # events, MCP responses, locally persisted label state — must distinguish
  # this sentinel from a performed write so they never claim labels that
  # were not applied. Detect via {GithubClient.label_write_suppressed?}.
  # @spec LABEL-INTEGRATION-004
  class LabelWriteSuppressed
    def self.instance = @instance ||= new.freeze

    def suppressed? = true
  end

  # Detects a policy-suppressed label write across result shapes: the
  # {LabelWriteSuppressed} sentinel returned by singular label writes, and
  # the `suppressed: true` flag carried by suppressed removal hashes (whose
  # shape callers already destructure).
  # @spec LABEL-INTEGRATION-004
  def self.label_write_suppressed?(result)
    return true if result.is_a?(LabelWriteSuppressed)

    result.is_a?(Hash) && result[:suppressed] == true
  end

  # Project clients are decorated here rather than at every caller so every
  # GitHub label mutation shares the same policy gate.
  class LabelWriteSuppressing < SimpleDelegator
    def initialize(client, project:)
      super(client)
      @project = project
    end

    def uncached = self.class.new(__getobj__.uncached, project: @project)

    def create_label(...) = write_or_suppressed { __getobj__.create_label(...) }
    def update_label(...) = write_or_suppressed { __getobj__.update_label(...) }
    def add_labels_to_issue(...) = write_or_suppressed { __getobj__.add_labels_to_issue(...) }
    def remove_label_from_issue(...) = write_or_suppressed { __getobj__.remove_label_from_issue(...) }
    def remove_labels_from_issue(...) = write_or_empty_removal { __getobj__.remove_labels_from_issue(...) }

    # Issue creation is not itself a label write, so it must survive
    # suppression — but the create request's `labels:` argument adds labels
    # in the same POST, so strip it when label writes are suppressed.
    # @spec LABEL-INTEGRATION-002
    def create_issue(repo, title:, body: "", labels: [], **options)
      labels = [] unless labels.blank? || write_allowed?
      __getobj__.create_issue(repo, title:, body:, labels:, **options)
    end

    # Updating an issue can replace all of its labels in the same request, so
    # preserve non-label updates while suppressing that replacement.
    # @spec LABEL-INTEGRATION-002
    def update_issue(repo, number, **options)
      options = options.except(:labels) unless write_allowed?
      __getobj__.update_issue(repo, number, **options)
    end

    # Trust-gated MCP mutations may select a fallback credential. Re-wrap it
    # so that selection cannot escape this project's label-write policy.
    def trusted_human_mutation_client
      return self unless __getobj__.respond_to?(:trusted_human_mutation_client)

      selected_client = __getobj__.trusted_human_mutation_client
      return self if selected_client.equal?(__getobj__)

      self.class.new(selected_client, project:)
    end

    private

    attr_reader :project

    def write_allowed?
      Labels::WritePolicy.allowed?(project: project)
    end

    # Suppressed writes return the explicit {LabelWriteSuppressed} sentinel so
    # outcome-reporting callers can tell a policy no-op from a performed write.
    # @spec LABEL-INTEGRATION-004
    def write_or_suppressed
      return yield if write_allowed?

      LabelWriteSuppressed.instance
    end

    # Keeps the removed/failed shape callers already destructure while
    # flagging the no-op. Detect via {GithubClient.label_write_suppressed?}.
    # @spec LABEL-INTEGRATION-004
    def write_or_empty_removal
      return yield if write_allowed?

      { removed: [], failed: [], suppressed: true }
    end
  end

  # @spec GITHUB-SYNC-011
  PASS_THROUGH_METHODS = %i[
    repository
    tree
    search_code
    search_issues
    pull_request
    issue
    ref
    matching_refs
    commit
    create_ref
    delete_ref
    create_contents
    update_contents
    pull_requests
    request_pull_request_review
  ].freeze
  INTERNAL_PASS_THROUGH_METHODS = (PASS_THROUGH_METHODS + %i[remove_label]).freeze

  # @spec GITHUB-SYNC-011
  class ErrorHandlingClient < SimpleDelegator
    def self.wraps(*method_names)
      method_names.each do |method_name|
        define_method(method_name) do |*args, **kwargs, &block|
          @error_handler.call do
            call_wrapped(method_name, *args, **kwargs, &block)
          end
        end
      end
    end

    wraps(*INTERNAL_PASS_THROUGH_METHODS)

    def initialize(octokit_client, error_handler:)
      super(octokit_client)
      @error_handler = error_handler
    end

    private

    def call_wrapped(method_name, *args, **kwargs, &block)
      __getobj__.public_send(method_name, *args, **kwargs, &block)
    end
  end

  def self.delegates_to_client(*method_names)
    method_names.each do |method_name|
      define_method(method_name) do |*args, **kwargs, &block|
        client.public_send(method_name, *args, **kwargs, &block)
      end
    end
  end

  delegates_to_client(*PASS_THROUGH_METHODS)

  attr_reader :client, :health_endpoint

  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
  def hosted_ci_implementation_sha256 = self.class.const_get(:IMPLEMENTATION_SHA256)

  # @param token [String] GitHub personal access token
  # @param health_endpoint [String] Stable health-state key for the auth principal
  # @param token_refresher [Proc, nil] Called with no args on 401 to obtain a
  #   fresh token. Expected to clear any token cache and return a new token
  #   string. When provided, a single retry is attempted before raising
  #   AuthenticationError. Used by App-backed projects whose installation
  #   tokens can become stale mid-process (RDR-030).
  # @param options [Hash] Additional Octokit client options
  def initialize(token:, health_endpoint: GithubHealthState::DEFAULT_ENDPOINT, token_refresher: nil, cache_reads: true, **options)
    @cache_reads = cache_reads
    @token = token
    @token_refresher = token_refresher
    @client_options = options
    @client = build_client(token)
    @health_endpoint = health_endpoint
    configure_middleware
  end

  # Independent client: execution revalidation never mutates another caller's cache policy.
  # @spec AUTO-MERGE-024
  def uncached
    self.class.new(token: @token, health_endpoint:, token_refresher: @token_refresher,
      cache_reads: false, **@client_options)
  end

  # @spec QUIET-MODE-002
  def add_comment(...)
    handle_errors { client.add_comment(...) }
  end

  # @spec QUIET-MODE-002
  def update_comment(...)
    handle_errors { client.update_comment(...) }
  end

  # Validates the token and returns user information.
  #
  # @return [Hash] User info with :login, :id, :name, :email, :scopes, :expires_at keys
  # @raise [AuthenticationError] if the token is invalid
  # @raise [RateLimitError] if rate limit is exceeded
  # @raise [ApiError] for other API errors
  def validate_token
    handle_errors do
      response = client.user
      {
        login: response.login,
        id: response.id,
        name: response.name,
        email: response.email,
        scopes: client.scopes,
        expires_at: token_expiration_from_response
      }
    end
  end

  # Returns the login of the authenticated user (or installation actor) this
  # client is operating as. Cached per-instance because the answer does not
  # change for the lifetime of the token. Callers should treat a nil return
  # as "identity unknown" and fall back to author-agnostic behavior.
  #
  # @return [String, nil] Downcased login, or nil if lookup failed.
  def authenticated_login
    return @authenticated_login if defined?(@authenticated_login)

    @authenticated_login = handle_errors { client.user.login&.downcase }
  rescue Error
    @authenticated_login = nil
  end

  # Fetches file contents from a repository.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param path [String] File path within the repository
  # @return [Sawyer::Resource] File content data (Base64-encoded)
  # @raise [NotFoundError] if the file does not exist
  # @raise [AuthenticationError] if access is denied
  def contents(repo, path:, ref: nil)
    opts = { path: path }
    opts[:ref] = ref if ref
    handle_errors { client.contents(repo, opts) }
  end

  def file_content(repo, path:, ref: nil)
    data = contents(repo, path: path, ref: ref)
    return data if data.is_a?(String)
    return nil unless data&.content

    Base64.decode64(data.content).force_encoding("UTF-8")
  end

  # Reports Git tree modes at +paths+ for the supplied commit. Tree modes
  # preserve symlinks as "120000", unlike the Contents API, which can
  # dereference an in-repository symlink to its target file.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param paths [Array<String>] Paths within the repository
  # @return [Hash<String, String, nil>] Git modes indexed by requested path
  # @raise [NotFoundError] if +ref+ does not exist
  # @raise [AuthenticationError] if access is denied
  # @spec PROJECT-READINESS-008
  def file_modes(repo, paths:, ref:)
    result_tree = tree(repo, ref, recursive: true)
    modes_by_path = result_tree.tree.index_by(&:path).transform_values(&:mode)
    return paths.index_with { |path| modes_by_path[path] } unless result_tree.truncated

    paths.index_with { |path| modes_by_path[path] || file_mode_from_path(repo, path, ref) }
  end

  def actions_run(repo, run_id, fresh: false)
    options = fresh ? { headers: { "Cache-Control" => "no-cache" } } : {}
    handle_errors { client.get("#{Octokit::Repository.path(repo)}/actions/runs/#{run_id}", **options) }
  end

  # @spec HOSTED-CI-EVIDENCE-003
  def workflow_run_artifacts(repo, run_id:)
    raise Error, "Invalid workflow identity" unless run_id.is_a?(Integer) && run_id.positive?

    handle_errors do
      response = client.get("#{Octokit::Repository.path(repo)}/actions/runs/#{run_id}/artifacts",
        per_page: 100, headers: { "Cache-Control" => "no-cache" })
      unless response.artifacts.is_a?(Array) && response.total_count == response.artifacts.size && response.total_count <= 100
        raise Error, "Workflow artifact evidence is truncated"
      end

      response.artifacts.map do |artifact|
        { id: artifact.id, name: artifact.name, size_in_bytes: artifact.size_in_bytes, digest: artifact.digest, expired: artifact.expired,
          workflow_run: { id: artifact.workflow_run&.id, head_sha: artifact.workflow_run&.head_sha,
            repository_id: artifact.workflow_run&.repository_id } }
      end
    end
  end

  # Authentication stays on GitHub's API hop; signed download URLs never leave
  # this transport. The caller's shared deadline covers refresh and download.
  # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-004
  def workflow_artifact_archive(repo, artifact_id:, deadline:)
    raise Error, "Invalid artifact identity" unless artifact_id.is_a?(Integer) && artifact_id.positive?
    unless deadline.is_a?(Numeric) && deadline.finite? && (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)).positive?
      raise ApiError, "Actions artifact deadline exceeded"
    end

    Timeout.timeout(remaining) do
      refreshed = false
      loop do
        response = actions_log_api_connection.get("#{Octokit::Repository.path(repo)}/actions/artifacts/#{artifact_id}/zip")
        if response.status == 401 && !refreshed && refresh_token!
          refreshed = true
          next
        end
        if response.status == 302
          location = approved_actions_artifact_uri!(response.headers["location"])
          bytes = download_actions_evidence(location, max_bytes: MAX_ACTIONS_ARTIFACT_BYTES,
            timeout: [ deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), ACTIONS_LOG_TOTAL_TIMEOUT ].min, resource: "artifact")
          record_github_health_success
          return bytes
        end

        raise_actions_log_api_error!(response, resource: "artifact")
      end
    end
  rescue Timeout::Error
    raise ApiError, "Actions artifact deadline exceeded"
  rescue Faraday::Error => error
    record_github_health_failure("Actions artifact request failed (#{error.class.name})")
    raise ApiError, "Actions artifact request failed"
  end

  # @spec MAIN-CI-003 MAIN-CI-006
  def rerun_workflow_run(repo, run_id)
    handle_errors do
      client.post("#{Octokit::Repository.path(repo)}/actions/runs/#{run_id}/rerun")
      true
    end
  end

  # Re-runs only the failed jobs in a GitHub Actions workflow run.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param run_id [String, Integer] The workflow run ID
  # @return [Boolean] true if the rerun was accepted
  # @raise [GithubClient::Error] on API errors
  def rerun_workflow_run_failed_jobs(repo, run_id)
    handle_errors do
      client.post("#{Octokit::Repository.path(repo)}/actions/runs/#{run_id}/rerun-failed-jobs")
      true
    end
  end

  # Lists repositories the token has push access to.
  # Filters by permissions.push to exclude repos where the token only
  # has metadata access (relevant for fine-grained PATs with selected repos).
  #
  # Note: GitHub's API does not expose fine-grained PAT repository scoping
  # on read operations, so this returns all repos the user has push access to
  # regardless of token configuration.
  #
  # @return [Array<Sawyer::Resource>] List of repositories
  # @raise [AuthenticationError] if the token is invalid
  # @raise [RateLimitError] if rate limit is exceeded
  def repositories
    handle_errors do
      repos = with_auto_paginate { client.repositories }
      repos.select { |r| r.permissions&.push }
    end
  end

  # Lists organizations the authenticated user belongs to.
  #
  # @return [Array<Sawyer::Resource>] Organization records with :login
  # @raise [AuthenticationError] if the token is invalid
  # @raise [RateLimitError] if rate limit is exceeded
  # @spec PROJECT-CREATION-004
  def organizations
    handle_errors do
      with_auto_paginate { client.organizations }
    end
  end

  # Creates a new repository under the authenticated user (or an
  # organization). Used by the blank-project creation flow (issue #3954).
  #
  # @param name [String] Repository name (GitHub naming rules apply)
  # @param organization [String, nil] Organization login to own the repo;
  #   nil creates under the authenticated user
  # @param private [Boolean] Whether the repository is private
  # @param description [String, nil] Short repository description
  # @param auto_init [Boolean] Whether GitHub seeds an initial commit so a
  #   default branch ref exists. Paid's worktree/branch machinery requires a
  #   base commit, so this defaults to true.
  # @return [Sawyer::Resource] The created repository
  # @raise [NotFoundError] if the target owner does not exist
  # @raise [AuthenticationError] if the token cannot create repos there
  # @raise [ApiError] for other API errors (e.g. name already taken)
  # @spec PROJECT-CREATION-002
  def create_repository(name, organization: nil, private: true, description: nil, auto_init: true)
    raise ArgumentError, "repository name cannot be blank" if name.blank?

    options = { private: private, auto_init: auto_init }
    options[:description] = description if description.present?
    options[:organization] = organization if organization.present?

    handle_errors { client.create_repository(name, options) }
  end

  # Lists issues for a repository.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param labels [String, Array<String>, nil] Label(s) to filter by
  # @param state [String] Issue state: "open", "closed", or "all"
  # @param options [Hash] Additional options passed to Octokit
  # @return [Array<Sawyer::Resource>] List of issues
  def issues(repo, labels: nil, state: "open", **options)
    handle_errors { client.issues(repo, issue_options(labels:, state:, options:)) }
  end

  # Lists every issue matching the requested filters.
  #
  # @return [Array<Sawyer::Resource>] List of issues across all pages
  def all_issues(repo, labels: nil, state: "open", **options)
    opts = issue_options(labels:, state:, options:)
    handle_errors { with_auto_paginate { client.issues(repo, opts) } }
  end

  # Lists files changed in a pull request.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @return [Array<String>] File paths changed in the pull request
  def pull_request_files(repo, number)
    handle_errors do
      with_auto_paginate { client.pull_request_files(repo, number) }
    end.map(&:filename)
  end

  # Compares the current named base and exact PR head, refusing incomplete
  # evidence rather than truncating a historical provider file list.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @param max_files [Integer] Maximum complete file list accepted
  # @param base_sha [String, nil] Admitted comparison base, when already captured
  # @param head_sha [String, nil] Admitted review head, when already captured
  # @return [Array<Hash>] :filename, :sha, :status, :additions, :deletions,
  #   :changes, :patch, :previous_filename (see #detailed_compare_files)
  # @spec REVIEW-VERIFY-007
  def detailed_pull_request_files(repo, number, max_files: 100, base_sha: nil, head_sha: nil)
    detailed_pull_request_comparison(repo, number, max_files:, base_sha:, head_sha:)[:files]
  end

  # Returns complete files and the merge base from one immutable comparison.
  # @spec REVIEW-VERIFY-007
  def detailed_pull_request_comparison(repo, number, max_files: 100, base_sha: nil, head_sha: nil)
    refs = pull_request_ref_oids(repo, number, named_base: true)
    raise IncompleteComparisonError, "Current pull request refs are unavailable" if refs[:base].blank? || refs[:head].blank?
    if (base_sha && base_sha != refs[:base]) || (head_sha && head_sha != refs[:head])
      raise ComparisonMovedError, "Pull request refs moved before comparison"
    end

    detailed_compare_evidence(repo, refs[:base], refs[:head], max_files:)
  end

  # Lists files changed between two immutable commits with full metadata,
  # refusing incomplete evidence above +max_files+. The caller supplies exact
  # SHAs so a concurrent ref change cannot replace the captured evidence.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param base [String] Base commit SHA
  # @param head [String] Head commit SHA
  # @param max_files [Integer] Maximum complete file list accepted
  # @raise [IncompleteComparisonError] if the local or upstream limit prevents a complete listing
  # @return [Array<Hash>] :filename, :status, :additions, :deletions, :changes, :patch
  def detailed_compare_files(repo, base, head, max_files: 100)
    detailed_comparison(repo, base, head, max_files:, require_merge_base: false)[:files]
  end

  # Returns the complete file list, merge base, and comparison status from the
  # same provider read.
  # @spec REVIEW-VERIFY-007
  def detailed_compare_evidence(repo, base, head, max_files: 100)
    detailed_comparison(repo, base, head, max_files:, require_merge_base: true)
  end

  def detailed_comparison(repo, base, head, max_files:, require_merge_base:)
    handle_errors do
      comparison = client.compare(repo, base, head)
      files = comparison.files
      # GitHub only returns up to 300 changed files, even with pagination:
      # https://docs.github.com/en/rest/commits/commits#compare-two-commits
      if !files.is_a?(Array) || files.size > max_files || files.size >= COMPARE_FILE_LIMIT ||
          !files.all? { |file| complete_comparison_file?(file) }
        raise IncompleteComparisonError, "GitHub comparison file evidence is incomplete"
      end

      merge_base_sha = comparison.merge_base_commit&.sha
      if require_merge_base && merge_base_sha.blank?
        raise IncompleteComparisonError, "GitHub comparison merge base is unavailable"
      end

      { files: compare_files_payload(files), merge_base_sha:, status: comparison.status.to_s }
    end
  end
  private :detailed_comparison

  # Compares two commits and returns the list of changed file paths.
  #
  # NOTE: GitHub's compare API returns a maximum of 300 files per response.
  # For very large diffs (e.g., a rebase onto a distant base), the result
  # may be silently truncated. This is unlikely for the narrow
  # commit-to-HEAD diffs this method currently serves, but callers doing
  # broader comparisons should be aware of the limit.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param base [String] Base commit SHA
  # @param head [String] Head commit SHA
  # @return [Array<String>] File paths changed between base and head
  def compare_changed_files(repo, base, head)
    handle_errors do
      comparison = client.compare(repo, base, head)
      (comparison.files || []).map(&:filename)
    end
  end

  # Compares two commits and returns the raw comparison payload
  # (status, ahead_by, behind_by, commits, files). Used by callers that
  # need the relationship between the two commits — e.g. whether the
  # base is reachable from the head (ahead), an ancestor (behind), the
  # same commit (identical), or on a divergent branch (diverged) — and
  # the minimal commit metadata (sha + message) for the range between
  # them. The +commits+ list is capped by GitHub (250 entries per
  # response) while +ahead_by+ reports the true range size, so callers
  # enumerating the range must treat +ahead_by+ > +commits.size+ as a
  # truncated (incomplete) range. Callers needing only the changed-file
  # list should use +compare_changed_files+; callers needing only the
  # summary should use +compare_summary+.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param base [String] Base commit SHA
  # @param head [String] Head commit SHA
  # @return [Sawyer::Resource] Raw comparison object with +status+,
  #   +ahead_by+, +behind_by+, +commits+, and +files+ attributes
  def compare(repo, base, head)
    handle_errors { client.compare(repo, base, head) }
  end

  # Compares two commits and returns bounded metadata suitable for public
  # change-summary generation.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param base [String] Base commit SHA
  # @param head [String] Head commit SHA
  # @return [Hash] Compare metadata with commits and changed files
  def compare_summary(repo, base, head)
    handle_errors do
      comparison = client.compare(repo, base, head)
      {
        ahead_by: comparison.ahead_by.to_i,
        total_commits: comparison.total_commits.to_i,
        commits: compare_commits_payload(comparison.commits || []),
        files: compare_files_payload(comparison.files || [])
      }
    end
  end

  # @spec AUTO-MERGE-013 AUTO-MERGE-015
  def tree_blobs(repo, sha)
    handle_errors do
      tree = client.tree(repo, sha, recursive: true)
      raise IncompleteTreeError, "Git tree for #{sha} was truncated" if tree.truncated

      Array(tree.tree).reject { |entry| entry.type == "tree" }.to_h do |entry|
        [ entry.path.to_s, { sha: entry.sha.to_s, mode: entry.mode.to_s } ]
      end
    end
  end

  # Creates an issue on a repository.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param title [String] Issue title
  # @param body [String] Issue body (Markdown supported)
  # @param labels [Array<String>] Label names to add
  # @param options [Hash] Additional options passed to Octokit
  # @return [Sawyer::Resource] The created issue
  def create_issue(repo, title:, body: "", labels: [], **options)
    handle_errors { client.create_issue(repo, title, body, labels: labels, **options) }
  end

  # Creates a pull request.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param base [String] The branch to merge into
  # @param head [String] The branch containing changes
  # @param title [String] Pull request title
  # @param body [String] Pull request description
  # @param options [Hash] Additional options (draft, etc.)
  # @return [Sawyer::Resource] The created pull request
  def create_pull_request(repo, base:, head:, title:, body: "", **options)
    handle_errors { client.create_pull_request(repo, base, head, title, body, **options) }
  end

  # Updates mutable pull-request metadata such as the body.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @param title [String, nil] Replacement title
  # @param body [String, nil] Replacement body
  # @return [Sawyer::Resource] The updated pull request
  def update_pull_request(repo, number, title: nil, body: nil)
    params = {}
    params[:title] = title if title
    params[:body] = body if body

    path = "#{Octokit::Repository.path repo}/pulls/#{number}"
    handle_errors { client.patch(path, params) }
  end

  # Updates an issue. Accepts the same keys the GitHub REST API does
  # (+state+, +state_reason+, +title+, +body+, ...); policy code only
  # uses it for lifecycle transitions today.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Issue number
  # @param options [Hash] Attributes to update on the issue
  # @return [Sawyer::Resource] The updated issue
  def update_issue(repo, number, **options)
    handle_errors { client.update_issue(repo, number, options) }
  end

  # Lists labels for a repository.
  #
  # @param repo [String] Repository in "owner/name" format
  # @return [Array<Sawyer::Resource>] List of labels
  def labels(repo)
    handle_errors { with_auto_paginate { client.labels(repo, per_page: 100) } }
  end

  # Fetches a single label by name.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param name [String] Label name
  # @return [Sawyer::Resource] The label
  # @raise [NotFoundError] When the label does not exist
  def label(repo, name)
    handle_errors { client.label(repo, name) }
  end

  # Creates a label on a repository.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param name [String] Label name
  # @param color [String] Label color (hex without #)
  # @param description [String] Label description
  # @return [Sawyer::Resource] The created label
  def create_label(repo, name:, color:, description: "")
    handle_errors { client.add_label(repo, name, color, description: description) }
  end

  # Updates an existing label's color and/or description.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param name [String] Current label name
  # @param color [String] New color (hex without #)
  # @param description [String] New description
  # @return [Sawyer::Resource] The updated label
  def update_label(repo, name, color:, description: "")
    handle_errors { client.update_label(repo, name, color: color, description: description) }
  end

  # Adds labels to an issue or pull request.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Issue or PR number
  # @param labels [Array<String>] Label names to add
  # @return [Array<Sawyer::Resource>] Updated list of labels
  def add_labels_to_issue(repo, number, labels)
    handle_errors { client.add_labels_to_an_issue(repo, number, labels) }
  end

  def remove_label_from_issue(repo, number, label)
    handle_errors { client.remove_label(repo, number, label) }
  end

  # Removes multiple labels from an issue in individual API calls,
  # continuing past individual failures. This reduces call-site
  # boilerplate by centralizing the loop-and-rescue pattern.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Issue or PR number
  # @param labels [Array<String>] Label names to remove
  # @return [Hash] Results: { removed: [String], failed: [{ label:, error: }] }
  def remove_labels_from_issue(repo, number, labels)
    removed = []
    failed = []

    labels.each do |label|
      remove_label_from_issue(repo, number, label)
      removed << label
    rescue Error => e
      failed << { label: label, error: e.message }
    end

    { removed: removed, failed: failed }
  end

  # Probes whether the token has write access to a repository by creating
  # an unreferenced git blob. This is the only reliable way to check
  # fine-grained PAT repository scoping, since read endpoints report the
  # user's permissions rather than the token's.
  #
  # Creates a small unreferenced blob object per successful probe.
  # Standard Git GC prunes these after ~2 weeks, but GitHub's backend
  # GC behavior is not documented. Results are cached per client instance
  # to avoid repeated probes.
  #
  # @param repo [String] Repository in "owner/name" format
  # @return [Boolean] true if the token can write to the repo
  def write_accessible?(repo)
    @write_access_cache ||= {}
    return @write_access_cache[repo] if @write_access_cache.key?(repo)

    client.create_blob(repo, "probe")
    @write_access_cache[repo] = true
  rescue Octokit::Forbidden, Octokit::NotFound
    @write_access_cache[repo] = false
  end

  # Fetches CI check runs for a git ref (branch, tag, or SHA).
  # Paginates to collect all check runs (repos with many workflows
  # or matrix builds may exceed a single page).
  #
  # @param repo [String] Repository in "owner/name" format
  # @param ref [String] Git ref (branch name, tag, or SHA)
  # @return [Array<Hash>] Check runs with :name, :status, :conclusion,
  #   :html_url, and :details_url keys. +:status+ reflects execution
  #   progress ("queued", "in_progress", "completed") and is required
  #   by callers that gate on whether a check has finished.
  def check_runs_for_ref(repo, ref)
    handle_errors do
      all_check_runs = []
      total_count = 0
      page = 1

      loop do
        response = client.check_runs_for_ref(repo, ref, per_page: DEFAULT_CHECK_RUNS_PER_PAGE, page: page)
        total_count = response.total_count
        all_check_runs.concat(response.check_runs)
        break if all_check_runs.size >= response.total_count || response.check_runs.size < DEFAULT_CHECK_RUNS_PER_PAGE

        page += 1
        break if page > DEFAULT_CHECK_RUNS_MAX_PAGES
      end

      if all_check_runs.size < total_count
        Rails.logger.warn(
          message: "github_client.check_runs_pagination_truncated",
          repo: repo,
          ref: ref,
          total_count: total_count,
          fetched_count: all_check_runs.size,
          max_pages: DEFAULT_CHECK_RUNS_MAX_PAGES
        )
      end

      all_check_runs.map do |cr|
        {
          id: cr.id,
          head_sha: cr[:head_sha],
          app_slug: cr[:app]&.[](:slug),
          name: cr.name,
          status: cr.status,
          conclusion: cr.conclusion,
          html_url: cr.html_url,
          details_url: cr.details_url,
          workflow_run_id: actions_run_id_from_url(repo, cr.details_url),
          job_id: actions_job_id_from_url(cr.details_url),
          output_text: check_run_output_text(cr)
        }.merge(cr.to_h.slice(:started_at, :completed_at).compact)
      end
    end
  end

  # Fetches combined commit status with context count for a ref.
  # Returns both the state and the number of status contexts, which
  # lets callers distinguish "no CI configured" (pending + 0 contexts)
  # from "CI is running" (pending + N contexts).
  #
  # @param repo [String] Repository in "owner/name" format
  # @param ref [String] Git ref (branch name, tag, or SHA)
  # @return [Hash] { state: String, total_count: Integer }
  def combined_status(repo, ref)
    handle_errors do
      response = client.combined_status(repo, ref)
      { state: response.state, total_count: response.total_count }
    end
  end

  # @spec MAIN-CI-001 MAIN-CI-006
  def default_branch_head(repo, fresh: false)
    handle_errors do
      if fresh
        metadata = client.get(Octokit::Repository.path(repo), headers: { "Cache-Control" => "no-cache" })
        branch = metadata.default_branch
        unless metadata.full_name.to_s.casecmp?(repo) && metadata.id.is_a?(Integer) && metadata.id.positive? &&
            branch.is_a?(String) && branch.present? && branch.bytesize <= 255 && !branch.match?(/[[:cntrl:]]/)
          raise Error, "Repository identity unavailable"
        end
        reference = client.get("#{Octokit::Repository.path(repo)}/git/ref/heads/#{URI.encode_www_form_component(branch)}",
          headers: { "Cache-Control" => "no-cache" })
        sha = reference.object&.sha
        raise Error, "Repository revision unavailable" unless sha.is_a?(String) && sha.match?(/\A[0-9a-f]{40}\z/)

        next({ branch: branch, sha: sha, repository_id: metadata.id })
      end

      branch = client.repository(repo).default_branch
      { branch: branch, sha: client.ref(repo, "heads/#{branch}").object.sha }
    end
  end

  # Contents may dereference symlinks; bind workflow definitions to Git blob
  # modes and immutable revisions instead of trusting a returned text body.
  # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-003
  def workflow_definition(repo, path:, ref:)
    unless path.is_a?(String) && path.match?(%r{\A\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml\z})
      raise Error, "Invalid workflow path"
    end
    raise Error, "Workflow revision unavailable" unless ref.is_a?(String) && ref.match?(/\A[0-9a-f]{40}\z/)

    handle_errors do
      workflow = client.get("#{Octokit::Repository.path(repo)}/actions/workflows/#{File.basename(path)}",
        headers: { "Cache-Control" => "no-cache" })
      unless workflow.id.is_a?(Integer) && workflow.id.positive? && workflow.path == path && workflow.state == "active"
        raise Error, "Workflow definition unavailable"
      end
      result = client.tree(repo, ref, recursive: true)
      unless result.truncated == false && result.tree.is_a?(Array) && result.tree.size <= 100_000
        raise Error, "Workflow definition evidence is truncated"
      end
      entries = result.tree.select { |entry| entry.path == path }
      entry = entries.first
      unless entries.one? && entry.type == "blob" && %w[100644 100755].include?(entry.mode) &&
          entry.sha.is_a?(String) && entry.sha.match?(/\A[0-9a-f]{40}\z/)
        raise Error, "Workflow definition unavailable"
      end

      { workflow_id: workflow.id, path: path, definition_sha: entry.sha, source_sha: ref }
    end
  end

  # Exact-SHA proofs reject truncation; branch history is bounded discovery only.
  # @spec MAIN-CI-002 MAIN-CI-006
  def full_verification_runs(repo, sha: nil, branch:, event: "push")
    handle_errors do
      options = { head_sha: sha, event: event, branch: (branch if event == "push"), per_page: WORKFLOW_RUNS_PER_PAGE,
        headers: { "Cache-Control" => "no-cache" } }.compact
      response = client.repository_workflow_runs(repo, **options)
      raise Error, "Full verification workflow results are truncated" if sha && (response.total_count != response.workflow_runs.size || response.total_count > WORKFLOW_RUNS_PER_PAGE)

      response.workflow_runs.map do |run|
        { id: run.id, run_attempt: run.run_attempt, path: run.path, event: run.event, head_branch: run.head_branch,
          head_sha: run.head_sha, status: run.status, conclusion: run.conclusion, html_url: run.html_url }
      end
    end
  end

  # @spec MAIN-CI-009
  def workflow_attempt_jobs(repo, run_id:, attempt:)
    handle_errors do
      raise Error, "Invalid workflow identity" unless Integer(run_id).positive? && Integer(attempt).positive?

      response = client.get("repos/#{repo}/actions/runs/#{Integer(run_id)}/attempts/#{Integer(attempt)}/jobs", per_page: 100)
      raise Error, "Workflow job evidence is truncated" unless response.total_count == response.jobs.size && response.jobs.size <= 100

      response.jobs.map do |job|
        { id: job.id, run_id: job.run_id, head_sha: job.head_sha, name: job.name,
          status: job.status, conclusion: job.conclusion,
          steps: Array(job.steps).map { |step| { name: step.name, status: step.status, conclusion: step.conclusion } } }
      end
    end
  end

  # A POST binds default-branch policy and PR refs without the shared GET cache.
  # @spec MAIN-CI-009
  def pull_request_ci_context(repo, number)
    owner, name = repo.split("/", 2)
    query = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          defaultBranchRef { name target { oid } }
          pullRequest(number: $number) { baseRefOid headRefOid baseRefName merged mergeCommit { oid } }
        }
      }
    GRAPHQL
    data = graphql_request(query, owner: owner, name: name, number: number)
    raise_graphql_errors(data, context: "reading CI refs for #{repo}##{number}")
    repository = data.dig("data", "repository") || {}
    pr = repository["pullRequest"] || {}
    { base: pr["baseRefOid"], head: pr["headRefOid"], base_ref: pr["baseRefName"],
      default_branch: repository.dig("defaultBranchRef", "name"), default_sha: repository.dig("defaultBranchRef", "target", "oid"),
      merged: pr["merged"], merge_sha: pr.dig("mergeCommit", "oid") }
  end

  # Lists GitHub Actions workflow runs for a specific commit SHA, deduped to
  # the latest run per workflow file. Used as a fallback CI verifier when
  # callers cannot read the Checks API (e.g., fine-grained tokens, which
  # expose +Actions: Read+ but no Checks permission).
  #
  # Keep the highest run ID for each workflow, independent of response order.
  # Only a complete inventory can prove which exact-head runs it supersedes.
  # In viamin/paid, .github/workflows/pr-screenshots.yml and
  # .github/workflows/pr-screenshots-publish.yml are optional. Completed startup
  # failures are omitted only after an additional uncached read proves matching
  # workflow identity, canonical path and disabled_manually state. GitHub @ref
  # suffixes are normalized; optional lookup outages retain every run. Global
  # credential-refresh and rate-limit handling remain unchanged.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param sha [String] Commit SHA
  # @return [Array<Hash>] Workflow runs with :id, :workflow_id, :name, :status,
  #   :conclusion, :head_sha, :superseded_run_ids, and :html_url keys
  def workflow_runs_for_sha(repo, sha)
    handle_errors do
      response = client.repository_workflow_runs(repo, head_sha: sha, per_page: WORKFLOW_RUNS_PER_PAGE)

      truncated = !response.total_count.is_a?(Integer) || response.total_count != response.workflow_runs.size || response.total_count > WORKFLOW_RUNS_PER_PAGE

      if truncated
        Rails.logger.warn(
          message: "github_client.workflow_runs_pagination_truncated",
          repo: repo,
          sha: sha,
          total_count: response.total_count,
          fetched_count: response.workflow_runs.size
        )
      end

      latest_per_workflow = response.workflow_runs.group_by(&:workflow_id)
        .transform_values { |workflow| workflow.max_by { |run| run.id.to_i } }

      applicable = latest_per_workflow.values.reject do |run|
        !truncated && disabled_optional_startup?(repo, sha, run)
      end
      runs = applicable.map do |wr|
        superseded = unless truncated || wr.head_sha != sha || !wr.workflow_id.is_a?(Integer) || !wr.id.is_a?(Integer)
          response.workflow_runs.filter_map do |older|
            older.id if older.workflow_id == wr.workflow_id && older.head_sha == sha && older.id.is_a?(Integer) && older.id.positive? && older.id < wr.id
          end
        end
        {
          id: wr.id,
          workflow_id: wr.workflow_id,
          name: wr.name,
          status: wr.status,
          conclusion: wr.conclusion,
          head_sha: wr.head_sha,
          superseded_run_ids: superseded || [],
          html_url: wr.html_url
        }.merge(wr.to_h.slice(:run_attempt).compact)
      end

      # When the response is truncated, older workflow runs may have been
      # omitted — some of which could be failing or in-progress. Inject a
      # synthetic non-green entry so callers (conclusions_green?) refuse to
      # merge rather than treating a partial page as authoritative.
      if truncated
        runs << {
          id: 0,
          workflow_id: 0,
          name: "truncated_results_sentinel",
          status: "completed",
          conclusion: "failure",
          head_sha: sha,
          html_url: ""
        }
      end

      runs
    end
  end

  # Fetches raw GitHub Actions job logs for a check run when the run is backed
  # by an Actions job. Non-Actions checks do not expose logs through this API.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param check_run [Hash] Check run hash from +check_runs_for_ref+
  # @return [String] Raw log text, or an empty string when no job log is available
  # @spec GITHUB-SYNC-021
  def check_run_log(repo, check_run)
    job_id = check_run[:job_id] || actions_job_id_from_url(check_run[:details_url])
    return "" unless job_id

    log_location = actions_log_redirect(repo, job_id)
    log = log_location.is_a?(URI::HTTPS) ? download_actions_log(log_location) : log_location
    record_github_health_success
    log
  end

  # Fetches all conversation comments on an issue or pull request.
  # Uses auto_paginate to collect all comments, since the default page
  # size (~30) would miss newer comments on busy PRs.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Issue or PR number
  # @return [Array<Sawyer::Resource>] Comments (each has .user.login, .body, .created_at)
  def issue_comments(repo, number)
    handle_errors do
      with_auto_paginate { client.issue_comments(repo, number, per_page: 100, page: 1) }
    end
  end

  # Fetches issue timeline events such as label additions/removals.
  # Caps pagination at +max_pages+ (default 10 = 1 000 events) to avoid
  # unbounded API usage on long-lived issues.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Issue or PR number
  # @param max_pages [Integer] Maximum number of pages to fetch (default: 10)
  # @return [Array<Sawyer::Resource>] Events (each may include .event, .actor.login, .label.name)
  def issue_events(repo, number, max_pages: 10)
    handle_errors do
      all_events = []
      page = 1

      loop do
        batch = client.issue_events(repo, number, per_page: 100, page: page)
        all_events.concat(Array(batch))
        break if batch.size < 100 || page >= max_pages

        page += 1
      end

      all_events
    end
  end

  # @spec TDD-PR-009
  def recent_issue_events(repo, number)
    handle_errors do
      events = client.issue_events(repo, number, per_page: 100, page: 1)
      last_rel = client.last_response&.rels&.dig(:last)
      last_rel ? client.get(last_rel.href) : events
    end
  end

  # @spec TDD-PR-009
  def recent_repository_label_events(repo, label)
    handle_errors do
      path = "#{Octokit::Repository.path(repo)}/issues/events"
      matching = []
      (1..2).each do |page|
        events = client.get(path, per_page: 100, page:)
        matching.concat(events.select do |event|
          event[:issue]&.number && event[:label]&.name == label &&
            %w[labeled unlabeled].include?(event.event) && event.created_at
        end)
        break unless client.last_response&.rels&.key?(:next)
      end
      matching.group_by { |event| event.issue.number }
        .transform_values { |events| events.max_by { |event| [ event.created_at, event.id.to_i ] } }
    end
  end

  # Fetches the most recent page of conversation comments. Use this for
  # idempotency checks where auto-paginating all comments is unnecessary
  # and wastes API rate limit on long-lived PRs.
  #
  # IMPORTANT: GitHub's REST `/repos/{owner}/{repo}/issues/{number}/comments`
  # endpoint always returns comments in ascending order by ID and does NOT
  # honor `sort` or `direction` params — those are only supported on the
  # repo-level `/issues/comments` endpoint. To actually get the newest
  # comments, we probe the `Link: last` header on page 1 and re-fetch the
  # final page. When there is ≤1 page of comments, the first-page response
  # is already the authoritative answer.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Issue or PR number
  # @param pages [Integer] Number of most-recent pages to fetch (default: 1)
  # @return [Array<Sawyer::Resource>] Up to +pages * 100+ most-recent comments,
  #   each with .user.login, .body, .created_at. Order is ascending by ID
  #   across the returned slice so callers can safely take the tail.
  def recent_issue_comments(repo, number, pages: 1)
    handle_errors do
      first_page = client.issue_comments(repo, number, per_page: 100, page: 1)
      last_rel = client.last_response&.rels&.dig(:last)

      unless last_rel
        return tag_recent_issue_comments_metadata(first_page, multi_page: false, older_pages_available: false)
      end

      page_count = [ pages.to_i, 1 ].max
      recent_pages = []
      page_response = client.get(last_rel.href)
      recent_pages << Array(page_response)
      remaining_pages = page_count - 1

      while remaining_pages.positive?
        prev_rel = client.last_response&.rels&.dig(:prev)
        break unless prev_rel

        page_response = client.get(prev_rel.href)
        recent_pages << Array(page_response)
        remaining_pages -= 1
      end

      prev_rel = client.last_response&.rels&.dig(:prev)
      tag_recent_issue_comments_metadata(
        recent_pages.reverse.flatten,
        multi_page: true,
        older_pages_available: prev_rel.present?,
        next_older_page_url: prev_rel&.href
      )
    end
  end

  # Fetches a single older page of issue comments by URL.
  #
  # @param page_url [String] Full GitHub API URL for the page
  # @return [Array<Sawyer::Resource>] Comments with older_pages_available? and next_older_page_url metadata
  def fetch_issue_comment_page(page_url)
    handle_errors do
      page_response = client.get(page_url)
      prev_rel = client.last_response&.rels&.dig(:prev)
      tag_recent_issue_comments_metadata(
        Array(page_response),
        multi_page: true,
        older_pages_available: prev_rel.present?,
        next_older_page_url: prev_rel&.href
      )
    end
  end

  # Maximum issues fetched per GraphQL batch. Each issue becomes an aliased
  # field in the query, so GitHub's per-query complexity limit caps how many
  # we can include in a single request.
  ISSUES_BATCH_SIZE = 100
  MAX_COMMENTS_PER_ISSUE = 100

  CommentAuthor = Struct.new(:login, keyword_init: true)
  CommentNode = Struct.new(:created_at, :user, :body, :html_url, keyword_init: true)

  # Fetches the most recent comments for multiple issues in one or more GraphQL
  # requests. Replaces N×(2 × pages) REST calls with batched aliased queries.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param issue_numbers [Array<Integer>] Issue numbers to fetch comments for
  # @return [Hash{Integer => Array<CommentNode>}] Map of issue number to
  #   chronologically-sorted comments. Returns empty array per issue when none exist.
  def issue_comments_batch(repo, issue_numbers)
    return {} if issue_numbers.empty?

    owner, name = repo.split("/", 2)
    numbers = issue_numbers.map { |n| Integer(n) }

    result = {}
    numbers.each_slice(ISSUES_BATCH_SIZE) do |batch|
      result.merge!(issue_comments_batch_query(repo, owner, name, batch))
    end
    result
  end

  # Fetches review threads on a pull request via GraphQL.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @return [Array<Hash>] Threads with :id, :is_resolved, :comments keys
  # @spec FOCUSED-RUN-011
  def review_threads(repo, number)
    owner, name = repo.split("/", 2)
    query = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $number) {
            reviewThreads(first: 100) {
              nodes {
                id
                isResolved
                firstComment: comments(first: 1) {
                  nodes {
                    id
                    body
                    path
                    line
                    originalLine
                    author { login }
                    createdAt
                    originalCommit { oid }
                  }
                }
                recentComments: comments(last: 50) {
                  totalCount
                  nodes {
                    id
                    body
                    path
                    line
                    originalLine
                    author { login }
                    createdAt
                    originalCommit { oid }
                  }
                }
              }
            }
          }
        }
      }
    GRAPHQL

    data = graphql_request(query, owner: owner, name: name, number: number)
    raise_graphql_errors(data, context: "fetching review threads for #{repo}##{number}")
    threads = data.dig("data", "repository", "pullRequest", "reviewThreads", "nodes") || []

    threads.map do |thread|
      recent_comments = thread.dig("recentComments", "nodes") || []
      original_comment = thread.dig("firstComment", "nodes", 0)
      original_comment_id = original_comment&.dig("id").to_s.presence
      comment_count = thread.dig("recentComments", "totalCount").to_i
      raise IncompleteTreeError, "review thread #{thread["id"]} omitted its original comment" if comment_count.positive? && original_comment_id.nil?

      comments = [ original_comment, *recent_comments ].compact.uniq { |comment| comment["id"] }
      comments = review_thread_comments(thread["id"]) if comments.size != comment_count
      if comments.size != comment_count
        raise IncompleteTreeError, "review thread #{thread["id"]} omitted review comments"
      end

      {
        id: thread["id"],
        is_resolved: thread["isResolved"],
        comment_count: comment_count,
        original_comment_id: original_comment_id,
        comments: comments.map do |c|
          {
            id: c["id"], body: c["body"], path: c["path"], line: c["line"], original_line: c["originalLine"],
            author: c.dig("author", "login"),
            created_at: c["createdAt"], commit_id: c.dig("originalCommit", "oid")
          }
        end
      }
    end
  end

  # Reads the recorded PR base and head over uncached GraphQL.
  # named_base opts comparison readers into the current named branch tip.
  # @spec FOCUSED-RUN-011
  def pull_request_ref_oids(repo, number, named_base: false)
    owner, name = repo.split("/", 2)
    query = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $number) { baseRefOid baseRef { target { oid } } headRefOid }
        }
      }
    GRAPHQL

    data = graphql_request(query, owner: owner, name: name, number: number)
    raise_graphql_errors(data, context: "reading refs for #{repo}##{number}")
    pull_request = data.dig("data", "repository", "pullRequest") || {}

    base = named_base ? pull_request.dig("baseRef", "target", "oid") : pull_request["baseRefOid"]
    { base: base, head: pull_request["headRefOid"] }
  end

  # Resolves a review thread on a pull request via GraphQL.
  #
  # @param thread_node_id [String] The GraphQL node ID of the review thread
  # @return [Hash] The response data
  def resolve_review_thread(thread_node_id)
    query = <<~GRAPHQL
      mutation($threadId: ID!) {
        resolveReviewThread(input: { threadId: $threadId }) {
          thread { id isResolved }
        }
      }
    GRAPHQL

    graphql_request(query, threadId: thread_node_id)
  end

  # Resolves multiple review threads in a single GraphQL request using
  # aliased mutations. Each thread resolution is independent — partial
  # failures are reported per-thread without failing the entire batch.
  #
  # @param thread_node_ids [Array<String>] GraphQL node IDs of threads to resolve
  # @return [Hash] Per-thread results: { resolved: [String], failed: [{ id:, error: }] }
  def resolve_review_threads_batch(thread_node_ids)
    return { resolved: [], failed: [] } if thread_node_ids.empty?

    # Build aliased mutations: resolve_0, resolve_1, etc.
    mutations = thread_node_ids.each_with_index.map do |_id, i|
      "resolve_#{i}: resolveReviewThread(input: { threadId: $threadId_#{i} }) { thread { id isResolved } }"
    end

    variables_decl = thread_node_ids.each_with_index.map { |_, i| "$threadId_#{i}: ID!" }.join(", ")

    query = <<~GRAPHQL
      mutation(#{variables_decl}) {
        #{mutations.join("\n    ")}
      }
    GRAPHQL

    variables = thread_node_ids.each_with_index.each_with_object({}) do |(id, i), hash|
      hash[:"threadId_#{i}"] = id
    end

    data = graphql_request(query, **variables)

    resolved = []
    failed = []

    thread_node_ids.each_with_index do |thread_id, i|
      alias_key = "resolve_#{i}"
      result = data.dig("data", alias_key)
      errors = (data["errors"] || []).select { |e| e.dig("path")&.first == alias_key }

      if result&.dig("thread", "isResolved")
        resolved << thread_id
      elsif errors.any?
        failed << { id: thread_id, error: errors.map { |e| e["message"] }.join("; ") }
      else
        failed << { id: thread_id, error: "Thread not confirmed as resolved" }
      end
    end

    { resolved: resolved, failed: failed }
  end

  # Fetches reviews on a pull request.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @return [Array<Hash>] Reviews with :id, :user_login, :state, :body, :submitted_at, :commit_id keys (:body is always a String)
  # @raise [NotFoundError] if the pull request does not exist
  # @raise [IncompleteReviewsError] if pagination cannot prove the listing complete
  # @spec PROMPT-ASSEMBLY-026
  def pull_request_reviews(repo, number)
    handle_errors do
      pages = 0
      truncated = false
      reviews = with_auto_paginate do
        client.paginate("/repos/#{repo}/pulls/#{number}/reviews", per_page: 100) do |collected, response|
          pages += 1
          if pages + 1 >= PULL_REQUEST_REVIEWS_MAX_PAGES
            truncated = response.rels[:next].present?
            break collected.concat(Array(response.data))
          end

          collected.concat(Array(response.data))
        end
      end
      last_response = client.last_response
      if truncated || last_response.nil? || last_response.rels[:next].present?
        Rails.logger.warn(
          message: "github_client.pull_request_reviews_pagination_truncated",
          repo: repo,
          pr_number: number,
          max_pages: PULL_REQUEST_REVIEWS_MAX_PAGES,
          pages_observed: pages + 1
        )
        raise IncompleteReviewsError, "GitHub review listing is incomplete within its page or rate budget"
      end
      reviews.map do |r|
        {
          id: r.id,
          user_login: r.user&.login,
          state: r.state,
          body: r.body.to_s,
          submitted_at: parse_timestamp(r.submitted_at),
          commit_id: r.commit_id
        }
      end
    end
  end

  # Dismisses a pull request review. Requires write access on the repository
  # and the review must be in CHANGES_REQUESTED state.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param pull_number [Integer] Pull request number
  # @param review_id [Integer] The review ID to dismiss
  # @param message [String] Reason for dismissal
  def dismiss_pull_request_review(repo, pull_number, review_id, message:)
    handle_errors do
      client.dismiss_pull_request_review(repo, pull_number, review_id, message)
    end
  end

  # Deletes one of the authenticated user's PENDING pull request reviews.
  # GitHub rejects review creation with 422 while a pending review exists, so
  # interrupted review runs must clear theirs before retrying.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @param review_id [Integer] The pending review ID to delete
  def delete_pending_pull_request_review(repo, number, review_id)
    handle_errors do
      client.delete("#{Octokit::Repository.path(repo)}/pulls/#{number}/reviews/#{review_id}")
    end
  end

  # Replies to a review comment on a pull request.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param pull_number [Integer] Pull request number
  # @param comment_id [Integer] The ID of the review comment to reply to
  # @param body [String] Reply body (Markdown supported)
  # @return [Sawyer::Resource] The created reply
  def create_pull_request_comment_reply(repo, pull_number, comment_id, body)
    handle_errors do
      client.create_pull_request_comment_reply(repo, pull_number, body, comment_id)
    end
  end

  # Creates a pull request review.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @param event [String] One of "APPROVE", "REQUEST_CHANGES", "COMMENT"
  # @param body [String] Review body (Markdown supported)
  # @return [Sawyer::Resource] The created review
  def create_pull_request_review(repo, number, event:, body: "")
    handle_errors do
      client.create_pull_request_review(repo, number, event: event, body: body.to_s)
    end
  end

  # Creates a pull request review from a caller-built REST payload. Mirrors
  # what the review-creation proxy forwards for containerized review runs:
  # the payload may pin +commit_id+ and carry inline +comments+ entries with
  # +path+ / +line+ / +side+, which the convenience wrapper above cannot
  # express.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @param payload [Hash] REST "Create a review for a pull request" body
  # @return [Sawyer::Resource] The created review
  def create_pull_request_review_payload(repo, number, payload)
    handle_errors do
      client.post("#{Octokit::Repository.path(repo)}/pulls/#{number}/reviews", payload)
    end
  end

  # Dispatches a repository event for workflows triggered by repository_dispatch.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param event_type [String] Custom event name consumed by the workflow
  # @param client_payload [Hash] Arbitrary JSON payload delivered to the workflow
  # @return [Sawyer::Resource, nil] API response
  def dispatch_repository_event(repo, event_type:, client_payload: {})
    handle_errors do
      client.post("/repos/#{repo}/dispatches",
        event_type: event_type,
        client_payload: client_payload)
    end
  end

  # Requests review from bots on a pull request via GraphQL.
  #
  # The REST API for requesting reviews silently fails for bot re-requests
  # (returns 201 but does not actually create the review request). The GraphQL
  # requestReviews mutation with botIds reliably triggers bot reviews.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @param bot_node_ids [Array<String>] GraphQL node IDs of the bots (e.g. ["BOT_kgDOCnlnWA"])
  # @return [Hash] The response data
  def request_bot_review(repo, number, bot_node_ids:)
    pr_node_id = pull_request_node_id!(repo, number)

    query = <<~GRAPHQL
      mutation($pullRequestId: ID!, $botIds: [ID!]!) {
        requestReviews(input: { pullRequestId: $pullRequestId, botIds: $botIds }) {
          pullRequest { id }
        }
      }
    GRAPHQL

    graphql_request(query, pullRequestId: pr_node_id, botIds: bot_node_ids).tap do |response|
      raise_graphql_errors(response, context: "requesting bot review for #{repo}##{number}")
    end
  end

  # Checks pending review requests on a pull request.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @return [Hash] Review requests with :users and :teams keys
  def pull_request_review_requests(repo, number)
    handle_errors do
      response = client.pull_request_review_requests(repo, number)
      {
        users: (response.users || []).map(&:login),
        teams: (response.teams || []).map(&:slug)
      }
    end
  end

  # Marks a draft pull request as ready for review via GraphQL.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @return [Hash] The response data
  def mark_pull_request_ready(repo, number)
    node_id = pull_request_node_id!(repo, number)

    query = <<~GRAPHQL
      mutation($pullRequestId: ID!) {
        markPullRequestReadyForReview(input: { pullRequestId: $pullRequestId }) {
          pullRequest { id isDraft }
        }
      }
    GRAPHQL

    response = graphql_request(query, pullRequestId: node_id)
    raise_graphql_errors(response, context: "marking #{repo}##{number} ready for review")

    pr_result = response.dig("data", "markPullRequestReadyForReview", "pullRequest")
    raise ApiError.new("Unexpected response from markPullRequestReadyForReview") unless pr_result

    pr_result
  end

  # Merges a pull request.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @param merge_method [String] Merge method: "squash", "merge", or "rebase"
  # @param commit_title [String, nil] Custom commit title
  # @param commit_message [String, nil] Custom commit message
  # @param expected_head_sha [String, nil] Head SHA that must still be current
  # @return [Sawyer::Resource] The merge response
  def merge_pull_request(repo, number, merge_method: "squash", commit_title: nil, commit_message: nil, expected_head_sha: nil)
    options = { merge_method: merge_method }
    options[:commit_title] = commit_title if commit_title
    options[:commit_message] = commit_message if commit_message
    options[:sha] = expected_head_sha if expected_head_sha

    path = "#{Octokit::Repository.path repo}/pulls/#{number}/merge"
    handle_errors { client.put(path, options) }
  end

  # Merges a branch into another branch via the GitHub API.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param base [String] Branch to merge into
  # @param head [String] Branch to merge from
  # @param commit_message [String] Merge commit message
  # @return [Sawyer::Resource] The merge commit
  def merge(repo, base, head, commit_message: nil)
    options = { base: base, head: head }
    options[:commit_message] = commit_message if commit_message
    handle_errors { client.merge(repo, base, head, options) }
  end

  # Fetches code scanning alerts for a repository for the given state (default: "open").
  # Uses auto-pagination to get an authoritative snapshot of all alerts in the requested state.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param severity [String, nil] Filter by security severity: "low", "medium", "high", or "critical"
  # @param state [String] Alert state to filter by: "open", "dismissed", or "fixed"
  # @return [Array<Hash>] Alerts enriched with the instance for +default_branch+.
  # The alert list's most_recent_instance can belong to a different branch, so
  # it is never used as the remediation location without branch selection.
  # @spec GITHUB-SYNC-015
  # @spec GITHUB-SYNC-019
  def code_scanning_alerts(repo, severity: nil, state: "open", per_page: 100, default_branch: nil)
    handle_errors do
      params = { state: state, per_page: per_page }
      params[:severity] = severity if severity.present?

      all_alerts = client.paginate(
        "#{Octokit::Repository.path(repo)}/code-scanning/alerts",
        **params
      )

      # Analyses for a given ref are shared by every alert on that ref; fetch
      # each ref's list once per invocation instead of once per alert.
      analyses_cache = {}
      Array(all_alerts).map { |alert| code_scanning_alert_payload(repo, alert, default_branch:, analyses_cache:) }
    end
  end

  # Fetches the authoritative repository Dependabot-alert snapshot. The API
  # does not make an absent remediation PR a failure reason, so callers retain
  # that case as unknown. # @spec DEPENDABOT-COVERAGE-001
  def dependabot_alerts(repo, state: "open", per_page: 100)
    handle_errors do
      path = "#{Octokit::Repository.path(repo)}/dependabot/alerts"
      alerts = Array(client.paginate(path, state:, per_page:))
      next [] if alerts.empty?

      remediation_pull_requests = dependabot_remediation_pull_requests(repo, state:)
      alerts.map do |alert|
        dependabot_alert_payload(alert, remediation_pull_requests.fetch(alert.number, []))
      end
    end
  end

  # @spec DEPENDABOT-COVERAGE-002
  # A 404 deliberately escapes (instead of returning false here) so a
  # project client's WithFallback wrapper can retry the read with the PAT
  # before the caller concludes the repository has alerts disabled.
  def dependabot_alerts_enabled?(repo)
    handle_errors do
      client.get("#{Octokit::Repository.path(repo)}/vulnerability-alerts")
      true
    end
  end

  # @spec DEPENDABOT-COVERAGE-002
  def enable_dependabot_alerts(repo)
    handle_errors do
      client.put("#{Octokit::Repository.path(repo)}/vulnerability-alerts")
      true
    end
  end

  # Performs the smallest request that establishes whether the repository's
  # code-scanning alerts endpoint is available. Alert enrichment belongs to
  # reconciliation, not to the availability probe.
  # @spec GITHUB-SYNC-020
  def code_scanning_available?(repo)
    handle_errors do
      client.get("#{Octokit::Repository.path(repo)}/code-scanning/alerts", per_page: 1)
      true
    end
  end

  # Fetches terminal alert dispositions needed for reconciliation without the
  # per-alert instance and source enrichment used to create actionable issues.
  # @spec GITHUB-SYNC-019
  def code_scanning_alert_dispositions(repo, state:, per_page: 100)
    raise ArgumentError, "state must be fixed or dismissed" unless %w[fixed dismissed].include?(state)

    handle_errors do
      alerts = client.paginate(
        "#{Octokit::Repository.path(repo)}/code-scanning/alerts",
        state:, per_page:
      )
      Array(alerts).map { |alert| code_scanning_alert_disposition_payload(alert) }
    end
  end

  # Fetches a single code scanning alert with the same target-branch enrichment
  # as {#code_scanning_alerts} at a fixed API cost, regardless of how many
  # other alerts are open on the repository.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Alert number
  # @param default_branch [String, nil] Branch whose instance selects the remediation location
  # @return [Hash] Alert payload with the same keys as {#code_scanning_alerts} entries
  # @spec GITHUB-SYNC-015
  def code_scanning_alert(repo, number, default_branch: nil)
    handle_errors do
      alert = client.get("#{Octokit::Repository.path(repo)}/code-scanning/alerts/#{number}")
      code_scanning_alert_payload(repo, alert, default_branch:, analyses_cache: {})
    end
  end

  # Fetches normalized code-scanning analyses used to verify merged remediations.
  #
  # GitHub's list-analyses response carries required +error+/+warning+ strings
  # and identity fields, but no +status+ field. Each entry is normalized to a
  # status: "succeeded" (documented empty +error+ with complete identity,
  # including +tool.name+ and +category+ — both are required so a remediation
  # attempt with nil configuration cannot falsely match via +nil == nil+),
  # "failed" (non-blank +error+, retained verbatim), or "malformed" (any
  # documented field missing, so success cannot be affirmed). Success is never
  # inferred from HTTP 200 or +results_count+. The API lists analyses
  # newest-first.
  #
  # @return [Array<Hash>] Scanner analyses with :id, :status, :ref, :commit_sha,
  #   :tool_name, :category, :error, :warning, :created_at, :results_count
  # @spec EAGER-QUEUE-013
  def code_scanning_analyses(repo, per_page: 100)
    handle_errors do
      path = "#{Octokit::Repository.path(repo)}/code-scanning/analyses"
      client.paginate(path, per_page:).map { |analysis| code_scanning_analysis_payload(analysis) }
    end
  end

  private

  def file_mode_from_path(repo, path, ref)
    tree_at_path = tree(repo, ref)
    segments = path.split("/")
    segments.each_with_index do |segment, index|
      raise IncompleteTreeError, "GitHub tree response was truncated while resolving #{path}" if tree_at_path.truncated

      entry = tree_at_path.tree.find { |candidate| candidate.path == segment }
      return unless entry
      return entry.mode if index == segments.length - 1
      return unless entry.type == "tree"

      tree_at_path = tree(repo, entry.sha)
    end
  end

  def dependabot_alert_payload(alert, remediation_pull_requests)
    dependency = alert.dependency
    advisory = alert.security_advisory
    {
      number: alert.number, state: alert.state, dependency_name: dependency&.package&.name,
      dependency_ecosystem: dependency&.package&.ecosystem, manifest_path: dependency&.manifest_path,
      advisory_ghsa_id: advisory&.ghsa_id, advisory_cve_id: advisory&.cve_id,
      first_patched_version: alert.security_vulnerability&.first_patched_version&.identifier,
      remediation_pull_requests: remediation_pull_requests,
      evidence: { html_url: alert.html_url, created_at: alert.created_at, updated_at: alert.updated_at }
    }
  end

  def dependabot_remediation_pull_requests(repo, state:)
    owner, name = repo.split("/", 2)
    alerts = dependabot_vulnerability_alerts(owner, name, dependabot_alert_state(state))
    alerts.each_with_object({}) do |alert, pull_requests|
      pull_request = alert.dig("dependabotUpdate", "pullRequest")
      pull_requests[alert["number"]] = [ dependabot_remediation_pr(pull_request) ] if pull_request
    end
  end

  def review_thread_comments(thread_id)
    query = <<~GRAPHQL
      query($threadId: ID!, $after: String) {
        node(id: $threadId) {
          ... on PullRequestReviewThread {
            comments(first: 100, after: $after) {
              nodes {
                id
                body
                path
                line
                originalLine
                author { login }
                createdAt
                originalCommit { oid }
              }
              pageInfo { hasNextPage endCursor }
            }
          }
        }
      }
    GRAPHQL

    comments = []
    after = nil
    cursors = {}
    page_count = 0
    evidence_bytes = 0
    loop do
      raise IncompleteTreeError, "review thread #{thread_id} exceeded its page budget" if page_count >= REVIEW_THREAD_MAX_PAGES

      data = graphql_request(query, threadId: thread_id, after:)
      page_count += 1
      raise_graphql_errors(data, context: "fetching comments for review thread #{thread_id}")
      connection = data.dig("data", "node", "comments")
      raise IncompleteTreeError, "review thread #{thread_id} was unavailable" unless connection

      nodes = connection["nodes"] || []
      evidence_bytes += JSON.generate(nodes).bytesize
      comments.concat(nodes)
      if comments.size > REVIEW_THREAD_MAX_COMMENTS || evidence_bytes > REVIEW_THREAD_MAX_BYTES
        raise IncompleteTreeError, "review thread #{thread_id} exceeded its evidence budget"
      end

      page_info = connection["pageInfo"] || {}
      break unless page_info["hasNextPage"]

      after = page_info["endCursor"]
      raise IncompleteTreeError, "review thread #{thread_id} pagination returned no cursor" if after.blank?
      raise IncompleteTreeError, "review thread #{thread_id} pagination repeated cursor" if cursors.key?(after)

      cursors[after] = true
    end
    comments.uniq { |comment| comment["id"] }
  end

  def dependabot_vulnerability_alerts(owner, name, state)
    query = <<~GRAPHQL
      query($owner: String!, $name: String!, $after: String, $states: [RepositoryVulnerabilityAlertState!]) {
        repository(owner: $owner, name: $name) {
          vulnerabilityAlerts(first: 100, after: $after, states: $states) {
            nodes { number dependabotUpdate { pullRequest { number url state mergedAt } } }
            pageInfo { hasNextPage endCursor }
          }
        }
      }
    GRAPHQL

    alerts = []
    after = nil
    loop do
      data = graphql_request(query, owner:, name:, after:, states: [ state ])
      raise_graphql_errors(data, context: "fetching Dependabot updates for #{owner}/#{name}")
      connection = data.dig("data", "repository", "vulnerabilityAlerts") || {}
      alerts.concat(connection["nodes"] || [])
      page_info = connection["pageInfo"] || {}
      break unless page_info["hasNextPage"]

      after = page_info.fetch("endCursor")
      raise ApiError, "Dependabot update pagination returned no cursor" if after.blank?
    end
    alerts
  end

  def dependabot_alert_state(state)
    state.to_s.upcase.tr("-", "_")
  end

  def dependabot_remediation_pr(pr)
    { number: pr["number"], url: pr["url"], state: pr["state"].downcase, merged_at: pr["mergedAt"] }
  end

  def code_scanning_analysis_payload(analysis)
    {
      id: analysis.id.to_s,
      status: code_scanning_analysis_status(analysis),
      ref: analysis.ref&.delete_prefix("refs/heads/"),
      commit_sha: analysis.commit_sha,
      tool_name: analysis.tool&.name,
      category: analysis.category,
      error: analysis.error.to_s,
      warning: analysis.warning.to_s,
      created_at: analysis.created_at,
      results_count: analysis.results_count
    }
  end

  def code_scanning_analysis_status(analysis)
    return "failed" if analysis.error.is_a?(String) && analysis.error.present?
    return "malformed" unless analysis.error.is_a?(String) && analysis.warning.is_a?(String)
    return "malformed" if analysis.id.nil? || analysis.ref.blank? || analysis.commit_sha.blank?
    return "malformed" if analysis.tool&.name.blank? || analysis.category.blank?

    "succeeded"
  end

  def code_scanning_alert_payload(repo, alert, default_branch:, analyses_cache:)
    rule = alert.rule
    tool = alert.tool
    instances = code_scanning_alert_instances(repo, alert.number)
    target_ref = default_branch.present? ? "refs/heads/#{default_branch}" : nil
    target_instances = target_ref && instances ? instances.select { |instance| instance[:ref] == target_ref } : []
    selected = target_instances.one? ? target_instances.first : nil
    source_evidence = selected ? code_scanning_source_evidence(repo, selected) : {}

    {
      number: alert.number, state: alert.state, severity: rule&.security_severity_level,
      rule_id: rule&.id, rule_description: rule&.description, tool_name: tool&.name,
      dismissed_reason: alert.dismissed_reason, dismissed_comment: alert.dismissed_comment,
      dismissed_by: alert.dismissed_by&.login,
      summary: selected&.dig(:message),
      html_url: alert.html_url, created_at: alert.created_at,
      updated_at: alert.updated_at || alert.created_at, target_ref: target_ref,
      target_instances: target_instances, location: selected&.dig(:location),
      ref: selected&.dig(:ref), commit_sha: selected&.dig(:commit_sha),
      analysis_key: selected&.dig(:analysis_key), category: selected&.dig(:category),
      scan_time: selected && code_scanning_analysis_time(repo, selected, analyses_cache),
      source_excerpt: source_evidence[:excerpt],
      source_read_verified: source_evidence[:verified],
      location_context_status: location_context_status(target_ref, instances, target_instances)
    }
  end

  def code_scanning_alert_disposition_payload(alert)
    {
      number: alert.number, state: alert.state,
      dismissed_reason: alert.dismissed_reason, dismissed_comment: alert.dismissed_comment,
      dismissed_by: alert.dismissed_by&.login, html_url: alert.html_url,
      created_at: alert.created_at, updated_at: alert.updated_at || alert.created_at
    }
  end

  # Returns nil when the instances fetch fails so the payload can distinguish a
  # degraded fetch from a genuinely empty instance list.
  # Instance access is part of the remediation evidence boundary. Do not turn
  # an authorization or transport failure into an apparently ordinary missing
  # location: callers must be able to block remediation and report the cause.
  # @spec GITHUB-SYNC-019
  def code_scanning_alert_instances(repo, alert_number)
    path = "#{Octokit::Repository.path(repo)}/code-scanning/alerts/#{alert_number}/instances"
    instances = handle_errors { Array(client.paginate(path, per_page: 100)) }
    instances.map { |instance| code_scanning_instance(instance) }
  end

  def code_scanning_instance(instance)
    location = instance.location
    {
      ref: instance.ref, commit_sha: instance.commit_sha, analysis_key: instance.analysis_key,
      category: instance.category, analysis_created_at: instance.analysis_created_at,
      message: instance.message&.text,
      location: location && {
        path: location.path, start_line: location.start_line, end_line: location.end_line,
        start_column: location.start_column, end_column: location.end_column
      }
    }
  end

  # @spec GITHUB-SYNC-019
  def code_scanning_source_evidence(repo, instance)
    location = instance[:location]
    return {} unless location&.dig(:path) && instance[:commit_sha].present?

    source = file_content(repo, path: location[:path], ref: instance[:commit_sha])
    source_lines = source.to_s.lines
    start_line = [ location[:start_line].to_i - 3, 1 ].max
    end_line = [ location[:end_line].to_i + 3, source_lines.length ].min
    return { verified: source.present? } if source_lines.empty? || start_line > source_lines.length

    excerpt = source_lines[(start_line - 1)..(end_line - 1)].each_with_index.map do |line, index|
      "%4d | %s" % [ start_line + index, line ]
    end.join
    { excerpt:, verified: true }
  end

  def code_scanning_analysis_time(repo, instance, analyses_cache)
    path = "#{Octokit::Repository.path(repo)}/code-scanning/analyses"
    analyses_cache[instance[:ref]] ||= handle_errors do
      Array(client.paginate(path, ref: instance[:ref], per_page: 100))
    end
    analysis = analyses_cache[instance[:ref]].find do |candidate|
      candidate.analysis_key == instance[:analysis_key] && candidate.commit_sha == instance[:commit_sha]
    end
    analysis&.created_at || instance[:analysis_created_at]
  rescue GithubClient::Error
    instance[:analysis_created_at]
  end

  def location_context_status(target_ref, instances, target_instances)
    return "instance_fetch_failed" if instances.nil?
    return "target_branch_unknown" unless target_ref
    return "target_branch_instance_missing" if target_instances.empty?
    return "target_branch_instance_ambiguous" if target_instances.many?

    target_instances.first[:location].present? ? "available" : "location_missing"
  end

  public

  # Fetches reactions on a pull request (actually an issue endpoint in GitHub's API).
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @return [Array<Hash>] Reactions with :user_login, :content keys
  #   Content values: "+1", "-1", "laugh", "confused", "heart", "hooray", "rocket", "eyes"
  def pull_request_reactions(repo, number)
    handle_errors do
      reactions = with_auto_paginate do
        client.issue_reactions(repo, number, accept: "application/vnd.github.squirrel-girl-preview+json")
      end
      reactions.map do |r|
        {
          user_login: r.user&.login,
          content: r.content,
          created_at: parse_timestamp(r.created_at)
        }
      end
    end
  end

  # Includes both closing-keyword and manually linked Development issues.
  # Repository identity is retained because issue numbers are only unique
  # within a repository.
  def pull_request_closing_issue_references(repo, number)
    owner, name = repo.split("/", 2)
    query = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!, $after: String) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $number) {
            closingIssuesReferences(first: 100, after: $after) {
              nodes { number repository { nameWithOwner } }
              pageInfo { hasNextPage endCursor }
            }
          }
        }
      }
    GRAPHQL
    nodes = paginated_closing_issue_references(query, owner:, name:, number:)
    nodes.map { |node| { repository: node.dig("repository", "nameWithOwner"), number: node["number"] } }
  end

  # Fetches reactions on an issue (same API as PR reactions).
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Issue number
  # @return [Array<Hash>] Reactions with :user_login, :content keys
  def issue_reactions(repo, number)
    pull_request_reactions(repo, number)
  end

  private

  def paginated_closing_issue_references(query, owner:, name:, number:)
    nodes = []
    after = nil
    cursors = {}
    loop do
      data = graphql_request(query, owner:, name:, number:, after:)
      raise_graphql_errors(data, context: "fetching closing issue references for #{owner}/#{name}##{number}")
      connection = data.dig("data", "repository", "pullRequest", "closingIssuesReferences")
      raise ApiError, "Closing issue references were unavailable" unless connection

      nodes.concat(connection["nodes"] || [])
      page_info = connection["pageInfo"] || {}
      break unless page_info["hasNextPage"]

      after = page_info["endCursor"]
      raise ApiError, "Closing issue reference pagination returned no cursor" if after.blank?
      raise ApiError, "Closing issue reference pagination repeated cursor" if cursors.key?(after)

      cursors[after] = true
    end
    nodes
  end

  public

  # Fetches reactions on a specific issue comment.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param comment_id [Integer] The issue comment ID
  # @return [Array<Hash>] Reactions with :user_login, :content keys
  def issue_comment_reactions(repo, comment_id)
    handle_errors do
      reactions = with_auto_paginate do
        client.issue_comment_reactions(
          repo, comment_id,
          accept: "application/vnd.github.squirrel-girl-preview+json"
        )
      end
      reactions.map do |r|
        {
          user_login: r.user&.login,
          content: r.content,
          created_at: parse_timestamp(r.created_at)
        }
      end
    end
  end

  # Fetches review comments (line-level comments) on a pull request.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param number [Integer] Pull request number
  # @param per_page [Integer, nil] When set, fetches a single page of this size
  #   (no auto-pagination). When nil, auto-paginates all comments.
  # @param review_id [Integer, nil] Fetch complete, bounded evidence for this review only.
  # @return [Array<Hash>] Comments with :id, :user_login, :body, :created_at, :path, :pull_request_review_id keys
  # @spec REVIEW-PR-010
  def pull_request_review_comments(repo, number, per_page: nil, review_id: nil)
    handle_errors do
      if review_id
        raise IncompleteReviewsError, "Review publication requires complete comment evidence" if per_page

        next bounded_review_publication_comments(repo, number, review_id)
      end

      comments = if per_page
        client.pull_request_comments(repo, number, per_page: per_page)
      else
        with_auto_paginate do
          client.pull_request_comments(repo, number, per_page: 100)
        end
      end
      comments.map do |c|
        {
          id: c.id,
          user_login: c.user&.login,
          body: c.body.to_s,
          created_at: parse_timestamp(c.created_at),
          path: c.path,
          pull_request_review_id: c.pull_request_review_id
        }
      end
    end
  end

  # Fetches reactions on a specific pull request review comment.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param comment_id [Integer] The review comment ID
  # @return [Array<Hash>] Reactions with :user_login, :content keys
  def pull_request_review_comment_reactions(repo, comment_id)
    handle_errors do
      reactions = with_auto_paginate do
        client.pull_request_review_comment_reactions(
          repo, comment_id,
          accept: "application/vnd.github.squirrel-girl-preview+json"
        )
      end
      reactions.map do |r|
        {
          user_login: r.user&.login,
          content: r.content,
          created_at: parse_timestamp(r.created_at)
        }
      end
    end
  end

  # Maximum comments fetched per review thread in the batch GraphQL query.
  # Threads with more comments will be logged as truncated; reactions on
  # comments beyond this limit are not captured.
  MAX_COMMENTS_PER_THREAD = 50

  # Fetches review comments and their reactions in a single GraphQL request.
  # Replaces N+1 REST calls with one batched query.
  #
  # @param repo [String] Repository in "owner/name" format
  # @param pr_number [Integer] Pull request number
  # @param max_threads [Integer] Maximum number of review threads to fetch
  # @return [Array<Hash>] Reactions with :user_login, :content, :created_at keys
  def review_comment_reactions_batch(repo, pr_number, max_threads: 50)
    owner, name = repo.split("/", 2)
    query = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!, $maxThreads: Int!) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $number) {
            threads: reviewThreads(first: $maxThreads) {
              pageInfo { hasNextPage }
              nodes {
                comments(first: #{MAX_COMMENTS_PER_THREAD}) {
                  pageInfo { hasNextPage }
                  nodes {
                    databaseId
                    reactions(first: 100) {
                      pageInfo { hasNextPage }
                      nodes {
                        user { login }
                        content
                        createdAt
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    GRAPHQL

    data = graphql_request(
      query,
      owner: owner, name: name, number: pr_number, maxThreads: max_threads
    )

    raise_graphql_errors(data, context: "fetching review reactions for #{repo}##{pr_number}")

    pull_request = data.dig("data", "repository", "pullRequest")
    unless pull_request
      Rails.logger.warn(
        message: "github_client.pull_request_not_found",
        repo: repo, pr_number: pr_number
      )
      return []
    end

    threads_connection = pull_request["threads"] || {}
    if threads_connection.dig("pageInfo", "hasNextPage")
      Rails.logger.warn(
        message: "github_client.review_threads_truncated",
        repo: repo, pr_number: pr_number, max_threads: max_threads
      )
    end

    threads = threads_connection["nodes"] || []
    threads.flat_map do |thread|
      if thread.dig("comments", "pageInfo", "hasNextPage")
        Rails.logger.warn(
          message: "github_client.review_thread_comments_truncated",
          repo: repo, pr_number: pr_number
        )
      end
      comments = thread.dig("comments", "nodes") || []
      comments.flat_map do |comment|
        reactions_data = comment["reactions"] || {}
        if reactions_data.dig("pageInfo", "hasNextPage")
          # When reactions exceed the GraphQL page size (100), fall back to the
          # REST endpoint which auto-paginates. This intentionally re-fetches
          # reactions already returned by GraphQL rather than merging the two
          # result sets, trading a small amount of redundant data transfer for
          # simpler, more reliable code.
          begin
            pull_request_review_comment_reactions(repo, comment["databaseId"])
          rescue Error => e
            Rails.logger.warn(
              message: "github_client.comment_reaction_fallback_failed",
              comment_id: comment["databaseId"],
              error: e.message
            )
            []
          end
        else
          (reactions_data["nodes"] || []).map do |r|
            {
              user_login: r.dig("user", "login"),
              content: graphql_reaction_to_rest(r["content"]),
              created_at: parse_timestamp(r["createdAt"])
            }
          end
        end
      end
    end
  end

  # Gets the remaining rate limit. Returns 0 on transport/auth errors
  # so callers treating 0 as "exhausted" get a safe default.
  #
  # @return [Integer] Number of requests remaining
  def rate_limit_remaining
    client.rate_limit.remaining
  rescue Octokit::Error
    0
  end

  # Returns remaining rate limit count, raising on transport/auth failure
  # instead of returning 0. Use this when a false-positive "exhausted"
  # reading would cause incorrect control flow (e.g. proactive budget checks).
  #
  # @return [Integer] Number of requests remaining
  # @raise [Octokit::Error] on transport or auth failure
  def rate_limit_remaining!
    client.rate_limit.remaining
  end

  # Gets the rate limit reset time.
  #
  # @return [Time] When the rate limit resets
  def rate_limit_reset_at
    client.rate_limit.resets_at
  rescue Octokit::Error
    nil
  end

  # Gets the total rate-limit allowance for the current credential.
  # GitHub App installation tokens are limited per-installation (15,000/hr)
  # while PATs are limited per-user (5,000/hr).
  #
  # @return [Integer, nil] Total hourly requests allowed, or nil if unavailable
  def rate_limit_limit
    client.rate_limit.limit
  rescue Octokit::Error
    nil
  end

  # Checks if the rate limit is near exhaustion.
  #
  # @param threshold [Integer] Minimum remaining requests
  # @return [Boolean] true if remaining requests are below threshold
  def rate_limit_low?(threshold: 10)
    rate_limit_remaining < threshold
  end

  # Reads the full rate-limit snapshot (remaining/limit/reset) in a single
  # Octokit call. Use this when a caller needs all three figures together;
  # calling the individual +rate_limit_remaining+ / +rate_limit_limit+ /
  # +rate_limit_reset_at+ accessors each issues its own request because
  # Octokit does not cache across calls. Tolerates transport errors so a
  # failed probe never masks the result the caller is trying to surface.
  #
  # @return [Hash] { remaining: Integer, limit: Integer, reset_at: Time }.
  #   All three values are nil when the underlying request failed.
  def rate_limit_snapshot
    rl = client.rate_limit
    { remaining: rl.remaining, limit: rl.limit, reset_at: rl.resets_at }
  rescue Octokit::Error
    { remaining: nil, limit: nil, reset_at: nil }
  end

  # Maps GraphQL ReactionContent enum values to REST API content strings.
  GRAPHQL_REACTION_MAP = {
    "THUMBS_UP" => "+1",
    "THUMBS_DOWN" => "-1",
    "LAUGH" => "laugh",
    "HOORAY" => "hooray",
    "CONFUSED" => "confused",
    "HEART" => "heart",
    "ROCKET" => "rocket",
    "EYES" => "eyes"
  }.freeze

  private

  def bounded_review_publication_comments(repo, number, review_id)
    unless review_id.to_s.match?(/\A[1-9]\d*\z/)
      raise IncompleteReviewsError, "Review comment identity is unavailable"
    end

    path = "#{Octokit::Repository.path(repo)}/pulls/#{number}/reviews/#{review_id}/comments"
    records = []
    bytes = 0
    REVIEW_THREAD_MAX_PAGES.times do |index|
      page = client.get(path, per_page: 100, page: index + 1)
      unless page.is_a?(Array) && page.all? { |comment| comment.respond_to?(:to_h) && comment.to_h.is_a?(Hash) }
        raise IncompleteReviewsError, "Review comment page is malformed"
      end

      page_records = page.map { |comment| comment.to_h.deep_symbolize_keys }
      records.concat(page_records)
      bytes += page_records.to_json.bytesize
      if records.size > REVIEW_THREAD_MAX_COMMENTS || bytes > REVIEW_THREAD_MAX_BYTES
        raise IncompleteReviewsError, "Review comments exceed the evidence budget"
      end
      response = client.last_response
      raise IncompleteReviewsError, "Review comment pagination is unavailable" unless response
      next if response.rels[:next].present?

      return records.map { |record| normalize_review_publication_comment(record, review_id) }
    end
    raise IncompleteReviewsError, "Review comments remain incomplete at the page budget"
  end

  def normalize_review_publication_comment(record, review_id)
    unless record[:id].to_s.match?(/\A[1-9]\d*\z/) && record[:pull_request_review_id].to_s == review_id.to_s
      raise IncompleteReviewsError, "Review comment lineage is unavailable"
    end

    {
      id: record[:id],
      user_login: record[:user].is_a?(Hash) ? record[:user][:login] : nil,
      body: record[:body],
      created_at: parse_timestamp(record[:created_at]),
      path: record[:path],
      pull_request_review_id: record[:pull_request_review_id]
    }
  end

  def issue_comments_batch_query(repo, owner, name, issue_numbers)
    nodes_subquery = issue_numbers.map do |number|
      "      issue_#{number}: issue(number: #{number}) {\n" \
      "        comments: comments(last: #{MAX_COMMENTS_PER_ISSUE}) {\n" \
      "          nodes { author { login } body createdAt url }\n" \
      "          pageInfo { hasPreviousPage }\n" \
      "        }\n" \
      "      }"
    end.join("\n")

    query = <<~GRAPHQL
      query($owner: String!, $name: String!) {
        repository(owner: $owner, name: $name) {
          #{nodes_subquery}
        }
      }
    GRAPHQL

    data = graphql_request(query, owner: owner, name: name)
    raise_graphql_errors(data, context: "fetching issue comments for #{repo}")

    repository = data.dig("data", "repository") || {}

    result = {}
    issue_numbers.each do |issue_number|
      alias_name = "issue_#{issue_number}"
      issue_data = repository[alias_name]

      if issue_data.nil?
        result[issue_number] = []
        next
      end

      comments_connection = issue_data["comments"] || {}

      if comments_connection.dig("pageInfo", "hasPreviousPage")
        Rails.logger.warn(
          message: "github_client.issue_comments_truncated",
          repo: repo, issue_number: issue_number,
          max_comments: MAX_COMMENTS_PER_ISSUE
        )
      end

      nodes = comments_connection["nodes"] || []

      result[issue_number] = nodes
        .map { |node| build_comment_node(node) }
        .sort_by { |c| c.created_at || Time.at(0) }
    end

    result
  end

  def build_comment_node(node)
    CommentNode.new(
      created_at: parse_timestamp(node["createdAt"]),
      user: CommentAuthor.new(login: node.dig("author", "login")),
      body: node["body"],
      html_url: node["url"]
    )
  end

  def tag_recent_issue_comments_metadata(page, multi_page:, older_pages_available:, next_older_page_url: nil)
    page.instance_variable_set(:@multi_page, multi_page)
    page.instance_variable_set(:@older_pages_available, older_pages_available)
    page.instance_variable_set(:@next_older_page_url, next_older_page_url)
    page.define_singleton_method(:multi_page?) { @multi_page }
    page.define_singleton_method(:older_pages_available?) { @older_pages_available }
    page.define_singleton_method(:next_older_page_url) { @next_older_page_url }
    page
  end

  def configure_middleware
    client.middleware = Faraday::RackBuilder.new do |builder|
      builder.use Faraday::HttpCache, **http_cache_options if @cache_reads
      builder.use Faraday::Retry::Middleware,
        max: RETRY_MAX,
        interval: RETRY_INTERVAL,
        interval_randomness: RETRY_INTERVAL_RANDOMNESS,
        backoff_factor: RETRY_BACKOFF_FACTOR,
        retry_statuses: [ 429, 500, 502, 503, 504 ],
        exceptions: Faraday::Retry::Middleware::DEFAULT_EXCEPTIONS +
          [ Octokit::ServerError ],
        retry_block: ->(env:, options:, retry_count:, exception:, will_retry_in:) {
          Rails.logger.warn(
            message: "github_client.retry",
            url: env[:url].to_s,
            retry_count: retry_count,
            will_retry_in: will_retry_in,
            exception: exception&.class&.name
          )
        }
      builder.use Octokit::Middleware::FollowRedirects
      builder.use Octokit::Response::RaiseError
      builder.adapter Faraday.default_adapter
    end
  end

  def with_auto_paginate
    original = client.auto_paginate
    client.auto_paginate = true
    yield
  ensure
    client.auto_paginate = original
  end

  def issue_options(labels:, state:, options:)
    options.merge(state: state).tap { |opts| opts[:labels] = Array(labels).join(",") if labels }
  end

  def graphql_request(query, **variables)
    # Mutations are not idempotent — retrying them after a transient failure
    # (where the server may have applied the mutation before returning 5xx)
    # can cause duplicate side effects. Only retry read-only queries.
    conn = graphql_mutation?(query) ? graphql_connection_base : graphql_connection
    token_refreshed = false
    begin
      response = conn.post("/graphql") do |req|
        req.headers["Authorization"] = "token #{client.access_token}"
        req.body = { query: query, variables: variables }
      end
      response.body.tap { |data| raise_graphql_permission_errors(data) }
    rescue Faraday::UnauthorizedError
      if !token_refreshed && refresh_token!
        token_refreshed = true
        retry
      else
        raise AuthenticationError
      end
    rescue Faraday::Error => e
      raise ApiError.new(e.message)
    end
  end

  def raise_graphql_errors(data, context: nil)
    return unless data["errors"].present?

    errors = data["errors"]
    message = graphql_error_message(errors)
    prefix = context ? "GraphQL error #{context}: " : "GraphQL error: "
    raise ApiError.new("#{prefix}#{message}", status: graphql_error_status(errors))
  end

  def raise_graphql_permission_errors(data)
    errors = data["errors"] || []
    return unless errors.any? { |error| graphql_permission_error?(error) }

    raise ApiError.new(graphql_error_message(errors), status: 403)
  end

  def graphql_error_message(errors)
    errors.map { |error| error["message"] }.join(", ")
  end

  def graphql_error_status(errors)
    return 403 if errors.any? { |error| graphql_permission_error?(error) }
    return 422 if errors.any? { |error| graphql_unprocessable_error?(error) }

    nil
  end

  def graphql_permission_error?(error)
    error.dig("extensions", "type") == "FORBIDDEN" ||
      error["type"] == "FORBIDDEN" ||
      error["message"].to_s.include?("Resource not accessible by integration")
  end

  def graphql_unprocessable_error?(error)
    error["message"].match?(/unprocessable|cannot request|not available/i)
  end

  def graphql_mutation?(query)
    query.strip.start_with?("mutation")
  end

  def graphql_connection
    @graphql_connection ||= build_graphql_connection(with_retry: true)
  end

  def graphql_connection_base
    @graphql_connection_base ||= build_graphql_connection(with_retry: false)
  end

  def build_graphql_connection(with_retry:)
    Faraday.new(url: "https://api.github.com") do |f|
      f.request :json
      if with_retry
        f.request :retry,
          max: RETRY_MAX,
          interval: RETRY_INTERVAL,
          interval_randomness: RETRY_INTERVAL_RANDOMNESS,
          backoff_factor: RETRY_BACKOFF_FACTOR,
          methods: %i[post],
          retry_statuses: [ 429, 500, 502, 503, 504 ],
          exceptions: Faraday::Retry::Middleware::DEFAULT_EXCEPTIONS +
            [ Faraday::ServerError, Faraday::TooManyRequestsError ],
          retry_block: ->(env:, options:, retry_count:, exception:, will_retry_in:) {
            Rails.logger.warn(
              message: "github_client.graphql_retry",
              url: env[:url].to_s,
              retry_count: retry_count,
              will_retry_in: will_retry_in,
              exception: exception&.class&.name
            )
          }
      end
      f.response :json
      f.response :raise_error
      f.adapter Faraday.default_adapter
    end
  end

  def http_cache_options
    {
      store: TokenNamespacedStore.new(Rails.cache, cache_token_digest),
      shared_cache: false,
      serializer: JSON
    }
  end

  def cache_token_digest
    @cache_token_digest ||= Digest::SHA256.hexdigest(@token.to_s)
  end

  def pull_request_node_id(repo, number)
    owner, name = repo.split("/", 2)
    query = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $number) { id }
        }
      }
    GRAPHQL

    data = graphql_request(query, owner: owner, name: name, number: number)
    raise_graphql_errors(data, context: "resolving #{repo}##{number}")

    data.dig("data", "repository", "pullRequest", "id")
  end

  def pull_request_node_id!(repo, number)
    node_id = pull_request_node_id(repo, number)
    raise NotFoundError, "Could not find PR node ID for #{repo}##{number}" unless node_id

    node_id
  end

  def parse_timestamp(value)
    case value
    when Time then value
    when String then Time.parse(value)
    end
  end

  def actions_job_id_from_url(url)
    url.to_s[%r{/actions/runs/\d+/job/(\d+)}, 1]
  end

  def actions_run_id_from_url(repo, url)
    match = url.to_s.match(%r{\Ahttps://github\.com/#{Regexp.escape(repo)}/actions/runs/([1-9]\d{0,19})/job/[1-9]\d{0,19}(?:[?#].*)?\z}i)
    match[1].to_i if match
  end

  # Octokit follows cross-host redirects by replacing Authorization with a
  # literal dummy header. Actions log locations are already signed, and Azure
  # Blob rejects that dummy header. Keep authentication on the GitHub API hop
  # and make the approved signed-target hop explicitly anonymous instead.
  # @spec GITHUB-SYNC-021
  def actions_log_redirect(repo, job_id)
    token_refreshed = false
    loop do
      response = actions_log_api_connection.get("#{Octokit::Repository.path(repo)}/actions/jobs/#{job_id}/logs")
      if response.status == 401 && !token_refreshed && refresh_token!
        token_refreshed = true
        next
      end

      return approved_actions_log_uri!(response.headers["location"]) if response.status == 302
      return bounded_actions_log_body(response.body) if response.status.between?(200, 299)

      raise_actions_log_api_error!(response)
    end
  rescue Faraday::Error => error
    record_github_health_failure("Actions job log request failed (#{error.class.name})")
    raise ApiError.new("Actions job log request failed (#{error.class.name})")
  end

  def actions_log_api_connection
    connection = client.__getobj__.send(:client_without_redirects)
    connection.builder.delete(Octokit::Response::RaiseError)
    connection
  end

  def approved_actions_log_uri!(location)
    approved_actions_download_uri!(location, resource: :job_log, hosts: [])
  end

  # Artifact archives may be served by a GitHub-owned backend other than the
  # job-log storage account, so the artifact boundary admits GitHub's object
  # download host too. Every other target stays fail-closed.
  # @spec HOSTED-CI-EVIDENCE-004
  def approved_actions_artifact_uri!(location)
    approved_actions_download_uri!(location, resource: :artifact, hosts: ACTIONS_ARTIFACT_DOWNLOAD_HOSTS)
  end

  def approved_actions_download_uri!(location, resource:, hosts:)
    message = "Actions #{resource.to_s.tr('_', ' ')} redirect target is not approved"
    uri = URI.parse(location.to_s)
    host = uri.is_a?(URI::HTTPS) ? uri.host&.downcase : nil
    unless host.present? && uri.port == 443 && uri.userinfo.blank? && uri.fragment.blank? &&
        (host.end_with?(ACTIONS_LOG_BLOB_HOST_SUFFIX) || hosts.include?(host))
      raise RedirectNotApprovedError.new(message, resource:)
    end

    uri
  rescue URI::InvalidURIError
    raise RedirectNotApprovedError.new(message, resource:)
  end

  def raise_actions_log_api_error!(response, resource: "job log")
    case response.status
    when 401
      raise AuthenticationError
    when 404
      raise NotFoundError
    when 403
      if response.headers["x-ratelimit-remaining"].to_s == "0" ||
          response.headers["retry-after"].present? ||
          response.body.to_s.include?("rate limit")
        raise_actions_log_rate_limit!(response)
      end

      raise ApiError.new("Actions #{resource} request failed (status 403)", status: 403)
    when 429
      raise_actions_log_rate_limit!(response)
    else
      record_github_health_failure("Actions #{resource} request failed (status #{response.status})") if response.status >= 500
      raise ApiError.new("Actions #{resource} request failed (status #{response.status})", status: response.status)
    end
  end

  def raise_actions_log_rate_limit!(response)
    retry_after = Integer(response.headers["retry-after"], exception: false)
    retry_at = retry_after.seconds.from_now if retry_after&.positive?
    reset_epoch = Integer(response.headers["x-ratelimit-reset"], exception: false)
    primary_reset = Time.at(reset_epoch) if response.headers["x-ratelimit-remaining"].to_s == "0" && reset_epoch&.positive?
    reset_at = [ retry_at, primary_reset ].compact.max
    record_github_rate_limit(
      reset_at,
      remaining: response.headers["x-ratelimit-remaining"].to_i,
      limit: response.headers["x-ratelimit-limit"].to_i
    )
    raise RateLimitError.new(reset_at)
  end

  def download_actions_log(uri)
    download_actions_evidence(uri, max_bytes: MAX_ACTIONS_LOG_BYTES, timeout: ACTIONS_LOG_TOTAL_TIMEOUT, resource: "job log")
  end

  def download_actions_evidence(uri, max_bytes:, timeout:, resource:)
    raise ApiError, "Actions #{resource} deadline exceeded" unless timeout.positive?

    Timeout.timeout(timeout) do
      Net::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: true,
        open_timeout: ACTIONS_LOG_OPEN_TIMEOUT,
        read_timeout: ACTIONS_LOG_READ_TIMEOUT
      ) do |http|
        request = Net::HTTP::Get.new(uri.request_uri, actions_log_download_headers)
        result = nil
        http.request(request) { |response| result = read_actions_download_response(response, max_bytes:, resource:) }
        result
      end
    end
  rescue Net::OpenTimeout, Net::ReadTimeout, Timeout::Error, SocketError, SystemCallError, IOError, EOFError,
         OpenSSL::SSL::SSLError
    raise ApiError, "Actions #{resource} download request failed"
  end

  def actions_log_download_headers
    { "Accept" => "application/octet-stream", "User-Agent" => "PaidActionsLogReader/1.0" }
  end

  def read_actions_download_response(response, max_bytes:, resource:)
    unless response.is_a?(Net::HTTPSuccess)
      raise ApiError.new("Actions #{resource} download failed (status #{response.code})", status: response.code.to_i)
    end

    content_length = Integer(response["content-length"], exception: false)
    raise ApiError, "Actions #{resource} download exceeded configured size limit" if content_length && content_length > max_bytes

    body = +""
    response.read_body do |chunk|
      body << chunk
      raise ApiError, "Actions #{resource} download exceeded configured size limit" if body.bytesize > max_bytes
    end
    body
  end

  def bounded_actions_log_body(body)
    raise ApiError, "Actions job log download exceeded configured size limit" if body.to_s.bytesize > MAX_ACTIONS_LOG_BYTES

    body.to_s
  end

  def check_run_output_text(check_run)
    output = check_run.output
    return "" unless output

    [ output.title, output.summary, output.text ].compact_blank.join("\n\n")
  end

  def graphql_reaction_to_rest(content)
    GRAPHQL_REACTION_MAP.fetch(content, content)
  end

  # Extracts the token expiration from the GitHub API response header.
  # Fine-grained PATs include a `github-authentication-token-expiration` header
  # with a UTC timestamp. Classic PATs do not include this header.
  #
  # @return [Time, nil] Token expiration time, or nil if not available
  def token_expiration_from_response
    header = client.last_response&.headers&.[]("github-authentication-token-expiration")
    return unless header.present?

    parse_timestamp(header)
  rescue ArgumentError
    nil
  end

  def compare_commits_payload(commits)
    commits.map do |commit|
      {
        sha: commit.sha.to_s,
        message: commit.commit&.message.to_s
      }
    end
  end

  def complete_comparison_file?(file)
    return false unless file.respond_to?(:to_h) && !file.is_a?(Array)

    metadata = file.to_h.symbolize_keys
    return false unless %i[filename status sha].all? { |key| metadata[key].is_a?(String) && metadata[key].present? }
    return false unless COMPARISON_FILE_STATUSES.include?(metadata[:status])
    return false unless metadata[:sha].match?(/\A[0-9a-f]{40}\z/i)
    return false unless %i[additions deletions changes].all? { |key| metadata[key].is_a?(Integer) && metadata[key] >= 0 }
    return true unless %w[renamed copied].include?(metadata[:status])

    metadata[:previous_filename].is_a?(String) && metadata[:previous_filename].present?
  end

  # Blob SHAs and rename provenance ride along so downstream consumers can
  # mechanically verify byte-identical imports without re-fetching diffs
  # (@spec AUTO-MERGE-013).
  def compare_files_payload(files)
    files.map do |file|
      {
        filename: file.filename.to_s,
        sha: file.sha.to_s,
        status: file.status.to_s,
        additions: file.additions.to_i,
        deletions: file.deletions.to_i,
        changes: file.changes.to_i,
        patch: file.patch.to_s,
        previous_filename: file.previous_filename.to_s
      }
    end
  end

  def handle_errors
    token_refreshed = false
    begin
      result = yield
      record_github_health_success
      result
    rescue Octokit::Unauthorized => e
      if !token_refreshed && refresh_token!
        token_refreshed = true
        retry
      else
        raise AuthenticationError, e.message
      end
    rescue Octokit::NotFound => e
      raise NotFoundError, e.message
    rescue Octokit::TooManyRequests
      snapshot = rate_limit_snapshot
      record_github_rate_limit(snapshot[:reset_at], remaining: snapshot[:remaining], limit: snapshot[:limit])
      raise RateLimitError.new(snapshot[:reset_at])
    rescue Octokit::Forbidden => e
      if e.message.include?("rate limit")
        snapshot = rate_limit_snapshot
        record_github_rate_limit(snapshot[:reset_at], remaining: snapshot[:remaining], limit: snapshot[:limit])
        raise RateLimitError.new(snapshot[:reset_at])
      end
      raise ApiError.new(e.message, status: 403)
    rescue Octokit::ServerError => e
      record_github_health_failure(e.message)
      status = e.respond_to?(:response_status) ? e.response_status : nil
      raise ApiError.new(e.message, status: status)
    rescue Octokit::Error => e
      status = e.respond_to?(:response_status) ? e.response_status : nil
      raise ApiError.new(e.message, status: status)
    rescue Faraday::Error => e
      record_github_health_failure(e.message)
      raise
    end
  end

  def record_github_health_failure(error_message)
    GithubHealthState.current(endpoint: health_endpoint).record_failure!(error_message: error_message)
  rescue => e
    Rails.logger.warn(
      message: "github_client.health_state_record_failed",
      error: e.message
    )
  end

  def record_github_rate_limit(reset_at, remaining: nil, limit: nil)
    GithubHealthState.current(endpoint: health_endpoint)
      .mark_rate_limited!(reset_at: reset_at, remaining: remaining, limit: limit)
  rescue => e
    Rails.logger.warn(
      message: "github_client.rate_limit_record_failed",
      error: e.message
    )
  end

  def record_github_health_success
    state = GithubHealthState.find_by(endpoint: health_endpoint)
    return unless state && (state.failure_count > 0 || !state.circuit_closed? || state.rate_limited_until.present?)

    state.record_success!
  rescue => e
    Rails.logger.warn(
      message: "github_client.health_state_record_failed",
      error: e.message
    )
  end

  # Called from +handle_errors+ on 401. When a +token_refresher+ is
  # configured (App-backed projects), clears the stale installation token
  # from cache, mints a fresh one, and updates the Octokit client. Returns
  # true when a retry should be attempted, false when no refresher is
  # available or the refresh itself fails (so the caller raises
  # AuthenticationError).
  def refresh_token!
    return false unless @token_refresher

    new_token = @token_refresher.call
    return false if new_token.blank?

    @token = new_token
    @cache_token_digest = nil
    @client.__setobj__(build_octokit_client(new_token))
    configure_middleware

    Rails.logger.info(
      message: "github_client.token_refreshed_on_401",
      health_endpoint: health_endpoint
    )
    true
  rescue => e
    Rails.logger.warn(
      message: "github_client.token_refresh_failed",
      health_endpoint: health_endpoint,
      error: e.message
    )
    false
  end

  # @spec AUTO-MERGE-016
  def disabled_optional_startup?(repo, sha, run)
    return false unless repo == "viamin/paid"
    return false unless sha.is_a?(String) && !sha.empty? && run.head_sha == sha &&
      run.id.is_a?(Integer) && run.id.positive? && run.workflow_id.is_a?(Integer) && run.workflow_id.positive? &&
      run.status == "completed" && run.conclusion == "startup_failure"

    path = run[:path]
    return false unless path.is_a?(String)

    path = path.split("@", 2).first
    return false unless OPTIONAL_SCREENSHOT_WORKFLOW_PATHS.include?(path)

    workflow = client.get("repos/#{repo}/actions/workflows/#{run.workflow_id}", headers: { "Cache-Control" => "no-cache" })
    return false unless workflow.is_a?(Hash) || workflow.is_a?(Sawyer::Resource)
    return false unless workflow[:id].is_a?(Integer) && workflow[:id] == run.workflow_id &&
      workflow[:path] == path && workflow[:state] == "disabled_manually"

    Rails.logger.info(message: "github_client.optional_workflow_disabled", repo: repo, sha: sha,
      workflow_id: run.workflow_id, run_id: run.id, path: path, conclusion: run.conclusion)
    true
  rescue Octokit::Error, Faraday::Error => error
    raise if error.is_a?(Octokit::Unauthorized) || error.is_a?(Octokit::TooManyRequests) ||
      (error.is_a?(Octokit::Error) && error.response_status == 429) ||
      (error.is_a?(Octokit::Forbidden) && error.message.include?("rate limit"))

    Rails.logger.warn(message: "github_client.optional_workflow_state_unavailable", repo: repo, sha: sha,
      workflow_id: run.workflow_id, run_id: run.id, path: path, error_class: error.class.name)
    false
  end

  def build_client(token)
    ErrorHandlingClient.new(
      build_octokit_client(token),
      error_handler: ->(&block) { handle_errors(&block) }
    )
  end

  def build_octokit_client(token)
    Octokit::Client.new(
      access_token: token,
      auto_paginate: false,
      **@client_options
    )
  end

  class TokenNamespacedStore
    def initialize(store, namespace)
      @store = store
      @namespace = namespace
    end

    def read(key)
      @store.read(namespaced_key(key))
    end

    def write(key, value, **options)
      @store.write(namespaced_key(key), value, **options)
    end

    def delete(key)
      @store.delete(namespaced_key(key))
    end

    private

    def namespaced_key(key)
      "#{@namespace}:#{key}"
    end
  end
end
