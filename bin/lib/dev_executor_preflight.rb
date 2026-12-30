# frozen_string_literal: true

require "digest"
require "open3"
require "time"
require_relative "worker_admission_drain"
require_relative "dev_worker_snapshot"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016
  class DevExecutorPreflight
    Error = WorkerAdmission::AdmissionError
    POLICY = ".github/test-impact-policy.json"
    REQUIRED = %w[.github/workflows/ci.yml .github/workflows/system_tests.yml].freeze
    REGISTRY = "config/temporal_patch_guards.yml"
    REPLAYABLE = [ "app/temporal/workflows/agent_execution_workflow.rb", REGISTRY ].freeze
    PROBE = File.join(__dir__, "dev_executor_probe.rb")
    PREFIX = "executor_preflight:"
    CONFIGURATION = %w[.env .env.development .env.local .env.development.local config/master.key
                       config/credentials/development.key .bundle/config node_modules tmp/local_secret.txt].freeze

    def initialize(root, state, environment: ENV)
      @root = File.realpath(root)
      @state = state
      @environment = environment.to_h
      @target = state.fetch("target")
      @revision = state.fetch("revision")
      raise Error, "a separate exact executor worktree is required" unless DevWorkerSnapshot::REVISION.match?(@revision)
    end

    def validate_target
      raise Error, "executor transitions require development" unless @environment.fetch("RAILS_ENV", "development") == "development"

      target = File.realpath(@target)
      if target == @root || git(target, "rev-parse", "--show-toplevel") != target
        raise Error, "a separate exact executor worktree is required"
      end
      raise Error, "executor worktree belongs to another repository" unless common_directory(target) == common_directory(@root)
      unless git(target, "rev-parse", "HEAD") == @revision && git(target, "status", "--porcelain", "--untracked-files=normal").empty?
        raise Error, "executor source must remain clean and fixed"
      end

      readiness = File.expand_path(@state.fetch("readiness"))
      parent = File.dirname(readiness)
      unless parent == File.join(target, "tmp") && !File.symlink?(parent) && !File.symlink?(readiness)
        raise Error, "executor readiness must be a private directory under its own tmp"
      end
      if File.exist?(readiness)
        info = File.lstat(readiness)
        unless info.directory? && info.uid == Process.uid && (info.mode & 0o077).zero?
          raise Error, "executor readiness must be a private directory under its own tmp"
        end
      end
      target
    end

    def verify_shared_dependencies
      %w[package.json yarn.lock].each do |path|
        unless FileUtils.compare_file(File.join(@root, path), File.join(@target, path))
          raise Error, "existing JavaScript dependencies do not match the executor"
        end
      end
      true
    end

    def self.configuration_identity(info)
      [ info.dev, info.ino, info.size, info.mtime.to_i * 1_000_000_000 + info.mtime.nsec ]
    end

    def verify_configuration
      @state.fetch("configuration").each do |relative, expected|
        raise Error, "executor operating configuration changed" unless CONFIGURATION.include?(relative)

        source = File.join(@root, relative)
        destination = File.join(@target, relative)
        info = File.stat(source)
        identity = self.class.configuration_identity(info)
        unless identity.eql?(expected) && File.symlink?(destination) && File.realpath(destination) == File.realpath(source)
          raise Error, "executor operating configuration changed"
        end
      end
      true
    end

    def verify_evidence
      proof = WorkerAdmission.read_json(@state.fetch("verification"), private_file: true)
      raise Error, "main verification revision changed" unless proof["source_sha"] == @revision

      policy = JSON.parse(git(@target, "show", "#{@revision}:#{POLICY}"))
      raise Error, "main verification policy is unavailable" unless policy.is_a?(Hash)

      required = policy["required_workflows"]
      maximum_age = policy["max_age_seconds"]
      unless maximum_age.is_a?(Integer) && maximum_age.between?(1, 604_800)
        raise Error, "main verification freshness policy is unavailable"
      end
      unless required.is_a?(Hash) && required.size.between?(2, 20) && (REQUIRED - required.keys).empty?
        raise Error, "required main verification is unavailable"
      end
      records = proof["verified_runs"]
      unless records.is_a?(Array) && records.size == required.size && records.all?(Hash)
        raise Error, "main verification inventory is incomplete"
      end

      verified = required.map do |workflow, names|
        matches = records.select { |record| record["path"] == workflow }
        unless workflow.match?(%r{\A\.github/workflows/[A-Za-z0-9_-]+\.ya?ml\z}) && matches.one? &&
            names.is_a?(Array) && names.size.between?(1, 50) &&
            names.all? { |name| name.is_a?(String) && !name.strip.empty? && name.size <= 200 }
          raise Error, "main workflow verification is ambiguous"
        end
        verify_run(matches.first, names, maximum_age)
      end
      { "source_sha" => @revision, "verified_runs" => verified }
    end

    def verify_signing
      code = <<~RUBY
        Dotenv.load(".env.development.local", ".env.local", ".env.development", ".env")
        require "./config/application"
        key = ENV["SECRET_KEY_BASE"] || Rails.application.credentials.secret_key_base
        print "configured" if !ENV["SECRET_KEY_BASE_DUMMY"] && key.present?
      RUBY
      result = command("bundle", "exec", "ruby", "-rdotenv", "-e", code, cwd: @target, environment: @state.fetch("environment"), timeout: 30)
      raise Error, "existing development signing configuration is unavailable" unless result == "configured"
    end

    def preflight(idle:)
      agent = @state.fetch("old").fetch("agent")
      replay = replay_required?(agent.fetch("revision"))
      environment = @state.fetch("environment", {}).merge(
        "BUNDLE_FROZEN" => "true", "GOOD_JOB_EXECUTION_MODE" => "external",
        "GOOD_JOB_ENABLE_CRON" => "false", "GOOD_JOB_BOOTSTRAP_ON_START" => "false",
        "PAID_EXECUTOR_REPLAY_REQUIRED" => replay.to_s,
        "PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS" => replay ? previous_registry(agent.fetch("revision")) : nil
      )
      command("bundle", "check", cwd: @target, environment:, timeout: 60)
      output = command("bin/rails", "runner", PROBE, cwd: @target, environment:, timeout: 60)
      lines = output.lines.select { |line| line.start_with?(PREFIX) }
      raise Error, "executor preflight is unavailable" unless lines.one?

      result = JSON.parse(lines.first.delete_prefix(PREFIX))
      raise Error, "executor preflight is unavailable" unless result.is_a?(Hash)
      if replay && !result["workflow_replay"].is_a?(Array)
        raise Error, "workflow replay qualification is unavailable"
      end
      counts = result.values_at("active_runs", "executing_jobs")
      raise Error, "executor preflight is unavailable" unless counts.all? { |count| count.is_a?(Integer) && count >= 0 }

      WorkerAdmission.write_json(File.join(@root, "tmp/dev-worker-generations/executor-preflight.json"), result)
      expected = "development:#{@revision}:#{Digest::SHA256.hexdigest("")}"
      unless result["service_identity"] == agent.fetch("service_identity") && result["unknown_jobs"] == [] &&
          result["deployment_revision"] == expected
        raise Error, "executor service or queued-job compatibility is unavailable"
      end
      raise Error, "admitted work is still active; preserve its owners" if idle && counts.any?(&:positive?)

      result
    end

    private

    def common_directory(path)
      File.realpath(git(path, "rev-parse", "--path-format=absolute", "--git-common-dir"))
    end

    def verify_run(record, names, maximum_age)
      id, attempt, workflow = record.values_at("id", "run_attempt", "path")
      unless [ id, attempt ].all? { |number| number.is_a?(Integer) && number.positive? }
        raise Error, "main verification run identity is invalid"
      end
      actual = fetch("actions/runs/#{id}")
      expected = { "id" => id, "head_sha" => @revision, "path" => workflow, "head_branch" => "main", "event" => "push",
                   "status" => "completed", "conclusion" => "success", "run_attempt" => attempt }
      unless actual.is_a?(Hash) && actual.slice(*expected.keys).eql?(expected)
        raise Error, "main verification is unavailable or superseded"
      end

      timestamp = actual["updated_at"]
      unless timestamp.is_a?(String) && timestamp.match?(/(?:Z|[+-]\d{2}:\d{2})\z/)
        raise Error, "main verification time is unavailable"
      end
      age = Time.now - Time.iso8601(timestamp)
      raise Error, "main verification is expired or future dated" unless age.between?(-60, maximum_age)

      listing = fetch("actions/workflows/#{File.basename(workflow)}/runs?event=push&head_sha=#{@revision}&per_page=100")
      runs = inventory(listing, "workflow_runs", "latest main workflow proof is unavailable")
      unless runs.all? { |run| run["id"].is_a?(Integer) && run["id"].positive? } && runs.map { |run| run["id"] }.max == id
        raise Error, "latest main workflow proof is unavailable"
      end
      jobs = inventory(fetch("actions/runs/#{id}/attempts/#{attempt}/jobs?per_page=100"), "jobs",
        "main job verification exceeds its bound")
      names.each do |name|
        matches = jobs.select { |job| job["name"] == name }
        unless matches.one? && matches.first["status"] == "completed" && matches.first["conclusion"] == "success"
          raise Error, "required main verification did not execute successfully"
        end
      end
      expected.slice("id", "run_attempt", "path")
    end

    def inventory(response, key, message)
      rows = response[key] if response.is_a?(Hash)
      unless rows.is_a?(Array) && rows.size <= 100 && rows.size.eql?(response["total_count"]) && rows.all?(Hash)
        raise Error, message
      end
      rows
    end

    def fetch(endpoint)
      JSON.parse(command("gh", "api", "repos/viamin/paid/#{endpoint}", cwd: @root))
    end

    def replay_required?(original)
      raise Error, "unknown original workflow revision" unless DevWorkerSnapshot::REVISION.match?(original)

      changed = git(@target, "diff", "--name-only", "-z", "--no-renames", original, @revision, "--",
        "app/temporal/workflows", REGISTRY).split("\0")
      unless (changed - REPLAYABLE).empty?
        raise Error, "workflow replay source changed; qualify that transition separately before stopping"
      end
      !changed.empty?
    end

    def previous_registry(original)
      blob = "#{original}:#{REGISTRY}"
      size = git(@target, "cat-file", "-s", blob)
      raise Error, "previous workflow registry exceeds its qualification bound" unless size.match?(/\A\d+\z/) && size.to_i <= 65_536

      value = git(@target, "show", blob)
      raise Error, "previous workflow registry exceeds its qualification bound" if value.bytesize > 65_536

      value
    end

    def git(path, *arguments)
      command("git", *arguments, cwd: path)
    end

    def command(*arguments, cwd:, environment: {}, timeout: 10)
      output, status = Open3.capture2(@environment.merge(environment), "timeout", "--kill-after=2s", "#{timeout}s", *arguments,
        chdir: cwd, err: File::NULL)
      raise Error, "generation operation failed: #{File.basename(arguments.first)}" unless status.success?

      output.strip
    end
  end
end
