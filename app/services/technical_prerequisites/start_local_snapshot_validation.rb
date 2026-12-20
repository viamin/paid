# frozen_string_literal: true

require "digest"
require "faraday"

module TechnicalPrerequisites
  # Queues a private, immutable patch for execution only in a validation container.
  # @spec PARTIAL-CLOSEOUT-072
  class StartLocalSnapshotValidation
    MAX_PATCH_BYTES = 1.megabyte
    SHA256 = /\A[0-9a-f]{64}\z/i
    REVISION = /\A[0-9a-f]{40}\z/i
    FORBIDDEN_PATH = %r{(?:\A|/)\.env(?:[/\.]|\z)|(?:\A|/)config/(?:credentials|master\.key|secrets\.yml)(?:[/\.]|\z)|\.(?:pem|key)\z}i

    def self.call(...) = new(...).call

    def initialize(project:, issue:, actor:, requirement:, parent_revision:, patch:, patch_sha256:, criterion:, prepared_image_id: nil)
      @project, @issue, @actor, @requirement = project, issue, actor, requirement
      @parent_revision, @patch, @patch_sha256, @criterion = parent_revision, patch, patch_sha256, criterion
      @prepared_image_id = prepared_image_id
    end

    def call
      return failure("Project update permission is required.") unless ProjectPolicy.new(actor, project).update?
      return failure("Select an issue in this project.") unless issue&.project_id == project.id
      return failure("Select an immutable parent revision and explicit validation criterion.") unless REVISION.match?(parent_revision.to_s) && criterion.present?
      return failure("The parent revision is not available in this project's repository.") unless parent_revision_resolves?
      return failure("Select an enabled non-performance recipe for this project.") unless reviewed_requirement?
      return failure("The local snapshot is not a bounded, digest-verified safe patch.") unless snapshot.valid?
      environment = prepared_environment
      return failure(prepared_environment_error) unless environment

      run = AgentRun.transaction do
        created = AgentRun.create!(project:, issue:, initiating_user: actor, agent_type: "internal_agent", synthetic: true,
          goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, trigger_type: "manual", status: "queued",
          base_commit_sha: parent_revision, branch_name: "local-snapshot-validation-#{SecureRandom.hex(6)}",
          custom_prompt: "Validate #{criterion}",
          external_metadata: { RECIPE_KEY => recipe }.merge(environment))
        AgentRun.where(id: created.id).update_all(mcp_server_snapshot: [], tool_sidecar_snapshot: [])
        Audit::RecordEvent.call(action: "issue.updated", actor:, subject: issue,
          metadata: { operation: "queue_local_snapshot_validation", agent_run_id: created.id,
            parent_revision:, patch_sha256:, criterion: })
        created.reload
      end
      ProcessRunQueueJob.perform_later
      StartValidation::Result.new(status: :queued, agent_run: run, message: "Local snapshot validation queued.")
    end

    private

    attr_reader :project, :issue, :actor, :requirement, :parent_revision, :patch, :patch_sha256, :criterion, :prepared_image_id

    def snapshot = @snapshot ||= Patch.new(patch:, sha256: patch_sha256)

    # Admission resolves the pinned revision through the project's repository
    # credential so a well-formed SHA from another repository is rejected
    # before a run is created; execution still fetches and rechecks the pinned
    # commit itself. A project without a usable credential cannot resolve any
    # revision, so it is refused the same way an unknown revision is.
    # @spec PARTIAL-CLOSEOUT-072
    def parent_revision_resolves?
      client = project.client
      return false unless client

      resolved = client.commit(project.full_name, parent_revision.to_s.downcase).sha.to_s
      resolved.casecmp?(parent_revision.to_s)
    rescue GithubClient::Error, Faraday::Error
      false
    end

    def reviewed_requirement?
      requirement.check_type != "performance_measurement" && requirement.command.is_a?(String) && requirement.command.present? &&
        PreCommitRequirement.resolve(project:, user: actor).include?(requirement)
    end

    def recipe
      { "source_kind" => "local_snapshot", "parent_revision" => parent_revision, "patch" => patch,
        "patch_sha256" => patch_sha256.downcase, "patch_bytes" => patch.bytesize, "tested_files" => snapshot.files,
        "requirement_id" => requirement.id, "requirement_name" => requirement.name, "command" => requirement.command,
        "native_timeout_seconds" => requirement.native_timeout_seconds, "criterion" => criterion }
    end

    def prepared_environment
      return {} if prepared_image_id.blank?
      return @prepared_environment if defined?(@prepared_environment)

      selection = ReviewDependencyImages::Selection.for_local_snapshot(project:, image_id: prepared_image_id,
        parent_revision:, changed_paths: snapshot.files)
      @prepared_environment = { ReviewDependencyImages::Selection::KEY => selection }
    rescue ReviewDependencyImages::Selection::UnavailableError => error
      @prepared_environment_error = error.message
      @prepared_environment = nil
    rescue ArgumentError, ActiveRecord::RecordNotFound
      @prepared_environment = nil
    end

    def prepared_environment_error
      @prepared_environment_error || "The prepared environment is not compatible with this local snapshot."
    end

    def failure(message) = StartValidation::Result.new(status: :invalid, agent_run: nil, message:)

    class Patch
      # Only regular-file modes are supported. Git applies a symlink (120000)
      # or a gitlink (160000) without materializing the declared content, so
      # the accepted paths would not describe the snapshot the command runs
      # against.
      REGULAR_FILE_MODES = %w[100644 100755].freeze
      MODE_LINE = /\A(?:new file mode|deleted file mode|old mode|new mode) (\d{6})\z/
      INDEX_MODE_LINE = /\Aindex [0-9a-f]+\.\.[0-9a-f]+(?: (\d{6}))?\z/

      attr_reader :files

      def initialize(patch:, sha256:)
        @patch, @sha256 = patch, sha256
        @files = paths
      end

      def valid?
        patch.is_a?(String) && patch.encoding == Encoding::UTF_8 && patch.valid_encoding? && patch.bytesize.between?(1, MAX_PATCH_BYTES) &&
          SHA256.match?(sha256.to_s) && Digest::SHA256.hexdigest(patch).casecmp?(sha256) && files.present? && safe_paths? && safe_content?
      end

      private

      attr_reader :patch, :sha256

      def paths
        sections = patch.to_s.each_line.slice_before { |line| line.start_with?("diff --git ") }.to_a
        parsed = sections.map { |section| path_for(section) }
        return [] if parsed.empty? || parsed.any?(&:nil?)

        parsed.uniq.sort
      end

      def path_for(section)
        parts = section.first&.chomp&.split(" ")
        return unless parts&.length == 4 && parts[2].start_with?("a/") && parts[3].start_with?("b/")

        path = parts[2].delete_prefix("a/")
        return unless path == parts[3].delete_prefix("b/")
        headers = file_headers(section)
        return unless headers && (headers.empty? || valid_headers(path).include?(headers))

        path
      end

      def file_headers(section)
        old_lines = new_lines = 0
        hunk_changed = nil
        headers = []
        section.each do |line|
          if (counts = hunk_counts(line))
            return nil if old_lines.positive? || new_lines.positive? || hunk_changed == false

            old_lines, new_lines = counts
            hunk_changed = false
          elsif old_lines.positive? || new_lines.positive?
            return nil unless (remaining = counted_line(line, old_lines, new_lines, hunk_changed))

            old_lines, new_lines, hunk_changed = remaining
          elsif line.start_with?("--- ", "+++ ")
            headers << line.chomp.split("\t", 2).first
          end
        end
        old_lines.zero? && new_lines.zero? && hunk_changed != false ? headers : nil
      end

      # Consumes one hunk-body line the way git does: a removal uses an old
      # line, an addition a new line, and a context line (leading space or a
      # bare empty line) uses both. A line that cannot use its counter, a line
      # git would not recognize, a hunk header before the body completes, or a
      # body that ends short of its declared counts each mean the section is a
      # corrupt patch git rejects; such divergence would otherwise swallow
      # file headers inside the hunk body and hide their paths from the
      # admission checks. The no-newline marker consumes nothing.
      def counted_line(line, old_lines, new_lines, hunk_changed)
        return [ old_lines, new_lines, hunk_changed ] if line.start_with?("\\")

        old_used = line.start_with?("-") || context_line?(line)
        new_used = line.start_with?("+") || context_line?(line)
        return nil unless old_used || new_used
        return nil if old_used && !old_lines.positive?
        return nil if new_used && !new_lines.positive?

        changed = hunk_changed || line.start_with?("-", "+")
        [ old_lines - (old_used ? 1 : 0), new_lines - (new_used ? 1 : 0), changed ]
      end

      def context_line?(line)
        line.start_with?(" ") || line == "\n"
      end

      def hunk_counts(line)
        match = line.match(/\A@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@/)
        [ (match[1] || 1).to_i, (match[2] || 1).to_i ] if match
      end

      def valid_headers(path)
        [ [ "--- a/#{path}", "+++ b/#{path}" ], [ "--- /dev/null", "+++ b/#{path}" ],
          [ "--- a/#{path}", "+++ /dev/null" ] ]
      end

      def safe_paths?
        files.all? do |path|
          safe_components = path.split("/", -1).none? { |part| [ "", ".", ".." ].include?(part) }
          path.match?(%r{\A[\w./-]+\z}) && !path.start_with?("/") && safe_components && !FORBIDDEN_PATH.match?(path)
        end
      end

      def safe_content?
        !patch.match?(/^GIT binary patch$|^(?:rename|copy) (?:from|to) /) && declared_modes.all? { |mode| REGULAR_FILE_MODES.include?(mode) }
      end

      def declared_modes
        patch.to_s.each_line.filter_map { |line| declared_mode(line) }
      end

      def declared_mode(line)
        match = line.chomp.match(MODE_LINE) || line.chomp.match(INDEX_MODE_LINE)
        match && match[1]
      end
    end
  end
end
