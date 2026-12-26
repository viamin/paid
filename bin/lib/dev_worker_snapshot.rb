# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "securerandom"
require "set"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-010
  class DevWorkerSnapshot
    class Error < StandardError; end

    SOURCE_DIRECTORIES = %w[app bin lib config db docs spec .github .agents .devcontainer].freeze
    SECRET_DIRECTORIES = %w[.git .ssh .aws .codex .claude].freeze
    SECRET_EXTENSIONS = %w[.key .pem .p12 .pfx].freeze
    FILE_LIMIT = 16 * 1024**2
    TOTAL_LIMIT = 64 * 1024**2
    BRANCH_PREFIX = "paid/local-snapshot/"
    REVISION = /\A[0-9a-f]{40}\z/

    def initialize(root)
      @root = File.realpath(root)
      @environment = ENV.keys.grep(/\AGIT_/).to_h { |name| [ name, nil ] }
      @environment["GIT_OPTIONAL_LOCKS"] = "0"
    end

    def inputs
      raise Error, "resolve primary conflicts before taking a snapshot" unless git("diff", "--name-only", "--diff-filter=U").empty?

      changed = paths_from_git("diff", "--name-only", "-z", "HEAD")
      untracked = untracked_paths
      names = (changed | untracked.to_a).sort
      if names.size > 2048 || names.sum { |name| name.bytesize + 1 } > 16_384
        raise Error, "local snapshot exceeds the file bound"
      end

      digest = Digest::SHA256.new
      digest.update(git("rev-parse", "HEAD")).update(git("ls-files", "--stage", "-z"))
      total = 0
      files = names.to_h do |name|
        validate_path(name, untracked.include?(name))
        value = read_source(name)
        total += value.last.bytesize if value
        raise Error, "local snapshot exceeds the byte bound" if total > TOTAL_LIMIT

        digest.update(name).update("\0")
        if value
          mode, bytes = value
          digest.update(mode.to_s).update("\0").update(Digest::SHA256.digest(bytes))
        else
          digest.update("deleted\0")
        end
        [ name, value ]
      end
      [ digest.hexdigest, files ]
    end

    def capture(destination)
      signature, files = inputs
      identity = deployment_identity
      untracked = untracked_paths
      excluded = files.keys.select { |name| untracked.include?(name) && operational_note?(name) }
      files = files.except(*excluded)
      revision = git("rev-parse", "HEAD").strip
      capture_worktree(destination, revision) do |checkout|
        files.each { |name, value| write_source(checkout, name, value) }
        unless files.empty?
          git("--literal-pathspecs", "add", "--", *files.keys, cwd: checkout)
          git("commit", "-m", "chore(dev): freeze local worker source", cwd: checkout)
        end
        verify_primary(signature, identity)
        verify_clean(checkout)
        { "revision" => git("rev-parse", "HEAD", cwd: checkout).strip, "primary_revision" => revision,
          "primary_signature" => signature, "primary_deployment_revision" => identity,
          "files" => files.keys, "excluded_operational_notes" => excluded }
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
    def capture_commit(destination, revision)
      raise Error, "snapshot revision must be a full commit SHA" unless REVISION.match?(revision)
      resolved = git("rev-parse", "--verify", "#{revision}^{commit}").strip
      raise Error, "snapshot revision must identify a commit" unless resolved == revision

      signature, files = inputs
      identity = deployment_identity
      primary_revision = git("rev-parse", "HEAD").strip
      capture_worktree(destination, revision) do |checkout|
        verify_primary(signature, identity)
        raise Error, "pinned snapshot source changed during checkout" unless git("rev-parse", "HEAD", cwd: checkout).strip == revision

        verify_clean(checkout)
        { "revision" => revision, "capture_mode" => "commit", "primary_revision" => primary_revision,
          "primary_signature" => signature, "primary_deployment_revision" => nil,
          "observed_primary_deployment_revision" => identity, "files" => [], "excluded_primary_changes" => files.keys }
      end
    end

    def discard(destination, force: false)
      branch = git("branch", "--show-current", cwd: destination).strip
      raise Error, "refusing to discard a non-snapshot worktree" unless branch.start_with?(BRANCH_PREFIX)

      arguments = [ "worktree", "remove" ]
      arguments << "--force" if force
      git(*arguments, File.expand_path(destination))
      git("branch", "-D", branch)
    end

    def deployment_identity
      signal = File.join(@root, "app/services/trusted_measurements/deployment_signal.rb")
      return unless File.file?(signal)

      environment = @environment.merge(ENV.keys.grep(/\ABUNDLE/).to_h { |name| [ name, nil ] })
      %w[RUBYOPT RUBYLIB RUBYGEMS_GEMDEPS].each { |name| environment[name] = nil }
      code = 'print TrustedMeasurements::DeploymentSignal.current(root: ARGV.fetch(0), environment: "development")'
      output = run(environment, 30, "primary deployment identity is unavailable", RbConfig.ruby, "-r", signal, "-e", code, @root)
      raise Error, "primary deployment identity is unavailable" if output.empty?

      output
    end

    private

    def git(*args, cwd: @root)
      run(@environment, 120, "local snapshot Git operation failed: #{args.first}; checkout: #{cwd}",
        "git", "-C", cwd, *args)
    end

    def run(environment, seconds, message, *command)
      # Keep hooks under the same deadline as Git and leave stdout available
      # exclusively for the snapshot receipt.
      output, status = Open3.capture2(environment, "timeout", "--kill-after=2s", "#{seconds}s", *command, err: File::NULL)
      raise Error, message unless status.success?

      output.b
    end

    def untracked_paths
      paths_from_git("ls-files", "--others", "--exclude-standard", "-z").to_set
    end

    def paths_from_git(*arguments)
      paths = git(*arguments).force_encoding(Encoding::UTF_8)
      raise Error, "unsafe local snapshot path" unless paths.valid_encoding?

      paths.split("\0")
    end

    def operational_note?(name)
      %w[WORKLOG.md in_progress_sessions.md].include?(name) || File.fnmatch?("docs/auto-pick-unblock-queue-*.md", name, File::FNM_PATHNAME)
    end

    def validate_path(name, untracked)
      parts = name.split("/")
      extension = File.extname(name)
      unsafe = name.start_with?("/") || name.match?(/[\r\n]/) || parts.include?("..") ||
        parts.any? { |part| SECRET_DIRECTORIES.include?(part) || part.start_with?(".env") } ||
        (name.start_with?("config/credentials/") && extension != ".enc") || SECRET_EXTENSIONS.include?(extension.downcase)
      raise Error, "unsafe local snapshot path" if unsafe
      if untracked && !operational_note?(name) && !SOURCE_DIRECTORIES.include?(parts.first)
        raise Error, "untracked file is outside local source directories"
      end
    end

    def checked_path(root, name)
      name.split("/").reduce(root) do |parent, part|
        path = File.join(parent, part)
        raise Error, "local snapshot cannot capture symlink edits" if File.symlink?(path)

        path
      end
    end

    def read_source(name)
      path = checked_path(@root, name)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        raise Error, "unsupported local snapshot file" unless stat.file? && stat.size <= FILE_LIMIT

        bytes = file.read(FILE_LIMIT + 1) || "".b
        raise Error, "unsupported local snapshot file" if bytes.bytesize > FILE_LIMIT

        [ stat.mode & 0o7777, bytes ]
      end
    rescue Errno::ENOENT
      nil
    end

    def write_source(checkout, name, value)
      target = checked_path(checkout, name)
      if value.nil?
        File.unlink(target) if File.exist?(target)
        return
      end
      FileUtils.mkdir_p(File.dirname(target))
      File.open(target, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) do |file|
        file.write(value.last)
        file.chmod(value.first)
      end
    end

    def capture_worktree(destination, revision)
      checkout = File.expand_path(destination)
      FileUtils.mkdir_p(File.dirname(checkout), mode: 0o700)
      branch = BRANCH_PREFIX + SecureRandom.hex(16)
      begin
        git("worktree", "add", "-b", branch, checkout, revision)
        yield checkout
      rescue StandardError
        # A checkout hook can fail after Git has registered the new worktree.
        if File.directory?(checkout) && git("branch", "--show-current", cwd: checkout).strip == branch
          discard(checkout, force: true)
        end
        raise
      end
    end

    def verify_primary(signature, identity)
      unless inputs.first == signature && deployment_identity == identity
        raise Error, "primary source changed during snapshot capture"
      end
    end

    def verify_clean(checkout)
      unless git("status", "--porcelain", "--untracked-files=normal", cwd: checkout).empty?
        raise Error, "snapshot hooks left a changed source tree"
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    action, root, destination, revision = ARGV
    snapshot = Paid::DevWorkerSnapshot.new(root)
    result = case action
    when "inputs"
      signature, files = snapshot.inputs
      [ signature, files.keys ]
    when "capture"
      snapshot.capture(destination)
    when "capture_commit"
      snapshot.capture_commit(destination, revision)
    when "discard"
      snapshot.discard(destination)
      nil
    when "deployment_identity"
      snapshot.deployment_identity
    else
      raise Paid::DevWorkerSnapshot::Error, "unknown snapshot operation"
    end
    puts JSON.generate(result)
  rescue Paid::DevWorkerSnapshot::Error, SystemCallError, ArgumentError, TypeError, JSON::GeneratorError => error
    warn error.is_a?(Paid::DevWorkerSnapshot::Error) ? error.message : "local snapshot unavailable: #{error.class}"
    exit 1
  end
end
