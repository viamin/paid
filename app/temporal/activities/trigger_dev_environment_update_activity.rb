# frozen_string_literal: true

module Activities
  # Determines whether a merged PR requires a lightweight or full dev
  # environment update, then spawns `bin/dev-update` in a detached process.
  #
  # Only triggers for PRs merged on the Paid repository itself (detected via
  # TenantSetting.self_repo_full_name or the PAID_REPO_FULL_NAME env var).
  #
  # Lightweight update (git pull only):
  #   Changes no long-lived worker process retains — docs, specs, and
  #   web-autoloaded code such as controllers and views.
  #
  # Full restart (git pull + Overmind stop + bin/setup):
  #   Any changes matching FULL_RESTART_PATTERNS: worker-loaded application
  #   code (app/temporal/, app/services/, app/models/, app/jobs/ — the
  #   Temporal and GoodJob workers boot Rails once and keep the constants
  #   they loaded, so a pull alone cannot make them run new code), config
  #   changes, database migrations, Gemfile/lockfile or JS dependency/
  #   lockfile changes, bin/ scripts, lib/ code, or the Procfile. This list
  #   must stay in sync with bin/dev-update's restart_required_for_file.
  class TriggerDevEnvironmentUpdateActivity < BaseActivity
    activity_name "TriggerDevEnvironmentUpdate"

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-002
    FULL_RESTART_PATTERNS = [
      %r{\Aapp/temporal/},
      %r{\Aapp/services/},
      %r{\Aapp/models/},
      %r{\Aapp/jobs/},
      %r{\Aconfig/},
      %r{\Adb/migrate/},
      %r{\AGemfile},
      %r{\Ayarn\.lock\z},
      %r{\Apackage-lock\.json\z},
      %r{\Apackage\.json\z},
      %r{\Abin/},
      %r{\Alib/},
      %r{\AProcfile}
    ].freeze

    def execute(input)
      project = Project.find(input[:project_id])
      pr_number = input[:pr_number]

      unless self_repo?(project)
        logger.info(
          message: "dev_update.skipped_external_repo",
          project_id: project.id,
          pr_number: pr_number
        )
        return { triggered: false, reason: "not_self_repo" }
      end

      if ENV["PAID_EXECUTOR_REVISION"].present?
        logger.info(
          message: "dev_update.skipped_pinned_executor",
          project_id: project.id,
          pr_number: pr_number
        )
        return { triggered: false, reason: "pinned_recovery_executor" }
      end

      changed_files = fetch_changed_files(project, pr_number)
      return { triggered: false, reason: "no_changed_files" } if changed_files.empty?

      restart_trigger_files = full_restart_trigger_files(changed_files)
      mode = determine_update_mode(restart_trigger_files)
      return { triggered: false, reason: "spawn_failed" } unless trigger_update(
        mode: mode,
        project_id: project.id,
        pr_number: pr_number,
        changed_files: changed_files,
        restart_trigger_files: restart_trigger_files
      )

      logger.info(
        message: "dev_update.triggered",
        project_id: project.id,
        pr_number: pr_number,
        mode: mode,
        changed_files_count: changed_files.size,
        changed_files: changed_files,
        restart_trigger_files: restart_trigger_files
      )

      { triggered: true, mode: mode, changed_files_count: changed_files.size }
    end

    private

    def self_repo?(project)
      account = project.account
      paid_repo = account.tenant_setting&.self_repo_full_name.presence || ENV["PAID_REPO_FULL_NAME"]
      return false if paid_repo.blank?

      project.full_name.casecmp?(paid_repo)
    end

    def fetch_changed_files(project, pr_number)
      client = project.client
      client.pull_request_files(project.full_name, pr_number)
    rescue GithubClient::Error => e
      logger.warn(
        message: "dev_update.fetch_files_failed",
        project_id: project.id,
        pr_number: pr_number,
        error: e.message
      )
      []
    end

    def determine_update_mode(restart_trigger_files)
      restart_trigger_files.any? ? "full" : "lightweight"
    end

    def full_restart_trigger_files(changed_files)
      changed_files.select do |file|
        FULL_RESTART_PATTERNS.any? { |pattern| pattern.match?(file) }
      end
    end

    def trigger_update(mode:, project_id:, pr_number:, changed_files:, restart_trigger_files:)
      workspace = ENV.fetch("PAID_DEV_UPDATE_WORKSPACE", Rails.root.to_s)
      script = File.join(workspace, "bin/dev-update")
      flag = mode == "full" ? "--full" : "--lightweight"
      log_path = Rails.root.join("log", "dev-update", "dev-update.log")
      log_path.dirname.mkpath

      # Spawn detached so the Temporal worker (which runs under Overmind)
      # is not the parent — setsid creates a new session.
      pid = Process.spawn(
        {
          "WORKER_READINESS_FILE" => nil,
          "PAID_WORKER_STANDBY" => nil,
          "TEMPORAL_WORKER_MODE" => nil,
          "TEMPORAL_PROMETHEUS_BIND_ADDRESS" => nil,
          "BUNDLE_BIN_PATH" => nil,
          "BUNDLE_GEMFILE" => nil,
          "BUNDLER_SETUP" => nil,
          "BUNDLER_VERSION" => nil,
          "DEV_UPDATE_TRIGGER_SOURCE" => self.class.name,
          "DEV_UPDATE_TRIGGER_MODE" => mode,
          "DEV_UPDATE_PROJECT_ID" => project_id.to_s,
          "DEV_UPDATE_PR_NUMBER" => pr_number.to_s,
          "DEV_UPDATE_CHANGED_FILES" => changed_files.join("\n"),
          "DEV_UPDATE_RESTART_TRIGGER_FILES" => restart_trigger_files.join("\n"),
          "RUBYGEMS_GEMDEPS" => nil,
          "RUBYLIB" => nil,
          "RUBYOPT" => nil
        },
        "setsid", script, flag,
        out: [ log_path.to_s, "a" ],
        err: [ log_path.to_s, "a" ]
      )
      Process.detach(pid)

      logger.info(
        message: "dev_update.process_spawned",
        pid: pid,
        mode: mode,
        log_path: log_path.to_s,
        project_id: project_id,
        pr_number: pr_number,
        changed_files: changed_files,
        restart_trigger_files: restart_trigger_files
      )

      true
    rescue Errno::ENOENT, Errno::EACCES => e
      # Best-effort: if setsid or bin/dev-update is missing/not executable,
      # log and return gracefully rather than failing the activity.
      logger.warn(
        message: "dev_update.spawn_failed",
        mode: mode,
        error: e.message
      )
      nil
    end
  end
end
