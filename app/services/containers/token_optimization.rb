# frozen_string_literal: true

module Containers
  # Sets up rtk (shell-output compression) and CodeGraph (code knowledge graph)
  # inside agent containers to reduce token consumption during agent runs.
  #
  # Both tools are non-fatal optimizations — a failure to initialize either one
  # is logged as a warning and the agent run proceeds without the optimization.
  # @spec AGENT-HARNESS-008
  module TokenOptimization
    # Maps Paid runner keys to the extra flags rtk needs for that runner's
    # hook mechanism. Runners not listed here are skipped (rtk stays inert).
    # Claude/Copilot share the default init (no extra flags).
    # OpenCode local plugins block cold startup on dependency installs (#6071).
    RTK_RUNNER_FLAGS = {
      "claude" => %w[],
      "claude_code" => %w[],
      "copilot" => %w[],
      "codex" => %w[--codex],
      "gemini" => %w[--gemini],
      "cursor" => %w[--agent cursor]
    }.freeze

    # Runners whose rtk integration installs prompt-level instructions
    # (AGENTS.md) instead of a shell hook. rtk rejects --hook-only and
    # --auto-patch for these — the instructions file IS the integration, so
    # there is no hook to keep and no settings.json to auto-patch.
    RTK_HOOKLESS_RUNNERS = %w[codex].freeze

    CODEGRAPH_INIT_TIMEOUT = 120
    CODEGRAPH_INSTALL_TIMEOUT = 30
    RTK_INIT_TIMEOUT = 30
    # Reserved between the command's own deadline and the container watchdog,
    # which stops the whole container. A loaded host can take seconds to tear
    # down a killed exec; a one-second margin let the watchdog win that race
    # and destroy the workspace mid-run.
    WATCHDOG_MARGIN = 10

    # Initializes rtk hooks for the specific runner inside an already-started
    # container. For hook-based runners, --hook-only skips RTK.md (zero added
    # tokens) and --auto-patch makes setup non-interactive. Instructions-only
    # runners (codex) have no shell hook, so rtk rejects those flags and they
    # get a bare `rtk init -g`.
    def self.rtk_init_for_runner(container_service:, runner_key:)
      key = runner_key.to_s
      flags = RTK_RUNNER_FLAGS[key]
      return unless flags # runner not supported by rtk

      base = RTK_HOOKLESS_RUNNERS.include?(key) ? [] : %w[--auto-patch --hook-only]
      command = [ "rtk", "init", "-g", *base, *flags ]
      execute_optional(container_service, command, timeout: RTK_INIT_TIMEOUT)
      Rails.logger.info(message: "container_manager.rtk_initialized", runner: key)
    rescue => e
      Rails.logger.warn(
        message: "container_manager.rtk_init_failed",
        runner: key,
        error: e.message
      )
    end

    # Builds the CodeGraph knowledge graph inside the workspace and configures
    # the MCP server for all detected agents. Should be called after the repo
    # is cloned so the full tree is available for indexing.
    # @spec CONTAINER-RUNTIME-062
    def self.codegraph_setup(container_service:)
      codegraph_init(container_service: container_service)
      codegraph_install(container_service: container_service)
    end

    # Builds the graph in .codegraph/codegraph.db inside /workspace.
    def self.codegraph_init(container_service:)
      execute_optional(container_service, [ "codegraph", "init" ], timeout: CODEGRAPH_INIT_TIMEOUT)
      Rails.logger.info(message: "container_manager.codegraph_initialized")
    rescue => e
      Rails.logger.warn(
        message: "container_manager.codegraph_init_failed",
        error: e.message
      )
    end

    # Configures codegraph as a global MCP server for all detected agents.
    # Uses --location=global so project files (CLAUDE.md/AGENTS.md) are not
    # modified — the MCP config goes into each agent's global config on tmpfs.
    def self.codegraph_install(container_service:)
      execute_optional(
        container_service, [ "codegraph", "install", "--yes", "--location=global", "--no-permissions" ],
        env: { "CLAUDE_CONFIG_DIR" => "/home/agent/.claude" },
        timeout: CODEGRAPH_INSTALL_TIMEOUT
      )
      Rails.logger.info(message: "container_manager.codegraph_mcp_configured")
    rescue => e
      Rails.logger.warn(
        message: "container_manager.codegraph_install_failed",
        error: e.message
      )
    end

    def self.execute_optional(container_service, command, timeout:, **options)
      # Finish process termination before the outer watchdog stops the container.
      result = container_service.execute(
        [ "timeout", "--kill-after=1s", "#{timeout - WATCHDOG_MARGIN}s", *command ],
        timeout: timeout, **options
      )
      raise Provision::ExecutionError, result.error unless result.success?

      result
    end
    private_class_method :execute_optional
  end
end
