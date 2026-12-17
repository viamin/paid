# frozen_string_literal: true

require "json"
require "shellwords"

module AgentRuns
  # @spec LIVE-PREVIEW-005 LIVE-PREVIEW-011 LIVE-PREVIEW-013
  class VerificationPrompt
    RESULT_PATH = "tmp/paid-agent-verification.json".freeze
    APP_LOG_PATH = "tmp/paid-agent-verification-app.log".freeze
    APP_PID_PATH = "tmp/paid-agent-verification-app.pid".freeze
    TRANSIENT_PATHS = [ RESULT_PATH, APP_LOG_PATH, APP_PID_PATH ].freeze
    JOURNEY_GUIDE_PATH = ".paid/journeys.md".freeze

    Section = Data.define(:content, :fallback_result)

    def self.call(...)
      new(...).call
    end

    def initialize(agent_run:, repo_path:)
      @agent_run = agent_run
      @repo_path = repo_path
    end

    def call
      return Section.new(content: "", fallback_result: nil) unless evidence_applicable?
      return Section.new(content: render_criterion_section, fallback_result: nil) unless interactive_verification?

      runtime_plan = Screenshots::RuntimePlan.call(project: @agent_run.project, repo_path: @repo_path)
      fallback_result = runtime_plan.start_command_available? ? nil : missing_start_command_result(runtime_plan)

      Section.new(
        content: render_section(runtime_plan, fallback_result:),
        fallback_result:
      )
    rescue Screenshots::ConfigError => e
      Section.new(
        content: render_config_error_section(e) + journey_guide_section + render_criterion_section,
        fallback_result: {
          "status" => "skipped",
          "reason" => "verification_configuration_invalid",
          "summary" => "Verification configuration could not be parsed automatically.",
          "details" => e.message
        }
      )
    end

    private

    def evidence_applicable?
      @repo_path.present? && (interactive_verification? || issue_implementation?)
    end

    def interactive_verification?
      @agent_run.verification_applicable?
    end

    def issue_implementation?
      @agent_run.create_pr_goal? && @agent_run.issue_id.present?
    end

    def render_criterion_section
      <<~SECTION

        # Acceptance Criterion Evidence

        Before you finish, record criterion-level verification evidence by writing JSON to `#{RESULT_PATH}`:
        Keep this run-local file out of your Git commit and pull request.

        ```json
        {
          "agent_run_id": #{@agent_run.id.to_json},
          "status": "passed",
          "summary": "Short verification summary",
          "acceptance_criteria": [{
            "id": "AC-1",
            "status": "passed",
            "verification": {
              "kind": "permanent_system_test",
              "rationale": "The test exercises the persisted onboarding path.",
              "limitations": ["It does not establish external-provider behavior."],
              "inputs": #{example_criterion_inputs},
              "references": [{ "locator": "spec/system/onboarding_spec.rb:42", "result": "passed" }]
            }
          }]
        }
        ```

        #{criterion_evidence_instructions}
      SECTION
    end

    def example_criterion_inputs
      inputs = [ {
        "type" => "repository_file",
        "path" => "spec/system/onboarding_spec.rb",
        "revision" => "<PR_HEAD>",
        "digest" => "<SHA256>"
      } ]
      inputs << { "type" => "artifact", "path" => APP_LOG_PATH } if interactive_verification?
      JSON.generate(inputs)
    end

    def render_section(runtime_plan, fallback_result:)
      <<~SECTION

        # Interactive Verification

        Verification is enabled for this run. After you make the code changes, attempt an end-to-end self-check against the changed app before your final commit.

        Use the browser MCP tools meaningfully when the change has a browser-visible surface. At minimum, navigate to the app, exercise the changed flow when applicable, and record what you observed.

        Verification target:
        - App URL: `#{runtime_plan.base_url}`
        - Framework: `#{runtime_plan.framework || "unknown"}`
        - Setup commands: #{setup_commands_summary(runtime_plan)}
        - Preferred start command: #{start_command_summary(runtime_plan)}

        If you start the app yourself, use this pattern so the run captures a stable log file:

        ```bash
        mkdir -p tmp
        (#{launch_command_for(runtime_plan)}) > #{Shellwords.escape(APP_LOG_PATH)} 2>&1 &
        echo $! > #{Shellwords.escape(APP_PID_PATH)}
        ```

        After starting the app, capture its current log tail and inspect diagnostics while you can still act:

        ```bash
        tail -c 32768 #{Shellwords.escape(APP_LOG_PATH)} | curl --fail-with-body --connect-timeout 10 --max-time 30 \\
          -X PUT "$PAID_PROXY_URL/api/proxy/application-diagnostics" \\
          -H "X-Agent-Run-Id: $AGENT_RUN_ID" \\
          -H "X-Proxy-Token: $PROXY_TOKEN" \\
          -H "Content-Type: text/plain" \\
          --data-binary @-
        curl --fail-with-body --connect-timeout 10 --max-time 30 \\
          "$PAID_PROXY_URL/api/proxy/application-diagnostics" \\
          -H "X-Agent-Run-Id: $AGENT_RUN_ID" \\
          -H "X-Proxy-Token: $PROXY_TOKEN"
        ```

        Diagnostics are bounded and scoped to this run and revision. Unavailable instrumentation is unavailable
        evidence, never a passing check. Capture and inspect the log again if startup or browser verification fails.

        Record the verification result by writing JSON to `#{RESULT_PATH}` before you finish:
        Keep this run-local file out of your Git commit and pull request.

        ```json
        {
          "agent_run_id": #{@agent_run.id.to_json},
          "status": "passed",
          "summary": "Short verification summary",
          "app_url": "#{runtime_plan.base_url}",
          "start_command": #{json_string_or_null(runtime_plan.start_command)},
          "used_browser_tools": true,
          "browser_steps": ["Opened the changed page", "Exercised the updated flow"],
          "changed_surfaces": ["List the user-visible area you checked"],
          "acceptance_criteria": [{
            "id": "AC-1",
            "status": "passed",
            "verification": {
              "kind": "permanent_system_test",
              "rationale": "The system test exercises the persisted onboarding path.",
              "references": [{ "locator": "spec/system/onboarding_spec.rb:42", "result": "passed" }]
            }
          }],
          "artifacts": [{"kind": "app_log", "path": "#{APP_LOG_PATH}"}]
        }
        ```

        #{journey_guide_section}

        #{criterion_evidence_instructions}

        Allowed `status` values:
        - `passed` when the app started and the interactive check succeeded
        - `failed` when startup or browser verification exposed a problem; include `reason`
        - `skipped` when verification could not run or was not applicable; include `reason`

        If the normal start command is unavailable, you may determine an equivalent command yourself. If verification still cannot run, write a `skipped` result explaining why.#{fallback_reason_sentence(fallback_result)}
      SECTION
    end

    def criterion_evidence_instructions
      <<~INSTRUCTIONS.squish
        For every relevant acceptance criterion, include its `id`, `status`, and `verification` kind plus concrete
        inspectable references at this PR head. Use `permanent_system_test` for important user flows,
        `unit_or_service_test` for focused rules, `ephemeral_system_test` for PR-only one-off coverage, and
        `human_or_external_evidence` where automation cannot settle the criterion. Reference each test result,
        artifact, or external evidence explicitly. Do not infer a pass from a test name, agent prose, a broad suite,
        or browser steps. Criterion `status` must be `passed`, `failed`, `skipped`, or `not_run`. Record blocked,
        skipped, missing browser coverage, and human or external criteria without attached evidence as `skipped` or
        `not_run` with a reason. For a recorder input receipt, separately provide a concise `rationale`, limitations,
        and bounded `inputs`: #{supported_input_types}. Cite the inspected test file itself as a `repository_file`
        input and report the test outcome in `references`; Paid never re-runs or certifies a test command. Paid
        validates inputs mechanically but never treats a valid receipt as proof of the semantic coverage judgment.
      INSTRUCTIONS
    end

    # Only inputs Paid can check itself belong in a receipt. Test executions
    # and external references stay reported claims, and the recorder-owned
    # artifact exists only when the run retains the application log.
    def supported_input_types
      types = [ "use `repository_file` with `path`, the reviewed `revision`, and its SHA-256 `digest`" ]
      types << "use `artifact` with the run-owned app-log path `#{APP_LOG_PATH}`" if interactive_verification?
      types << "use `human_or_external` with an explicit URL/reason for evidence Paid cannot check"
      types.join("; ")
    end

    # @spec LIVE-PREVIEW-012
    def journey_guide_section
      return "" unless @agent_run.create_pr_goal? && journey_guide_available?

      <<~SECTION

        # Paid journey guide

        This checkout provides `#{JOURNEY_GUIDE_PATH}`. Read it before browser verification, select the journey that covers the changed surface, and follow its setup, seed, navigation, observation, and cleanup instructions. Record the actual steps and observed result in the verification JSON; the guide, a screenshot, or a claim alone is not proof of a criterion.
      SECTION
    end

    def journey_guide_available?
      File.file?(File.join(@repo_path, JOURNEY_GUIDE_PATH))
    end

    def render_config_error_section(error)
      <<~SECTION

        # Interactive Verification

        Verification is enabled for this run, but the screenshot/preview configuration could not be parsed automatically:

        `#{error.message}`

        If you can still determine how to start the app and verify the changed surface with browser MCP tools, do so and write the result JSON to `#{RESULT_PATH}`.
        Otherwise, write a `skipped` result with `reason: "verification_configuration_invalid"` and include the parsing error in `details`.
      SECTION
    end

    def setup_commands_summary(runtime_plan)
      commands = Array(runtime_plan.setup_commands)
      return "`none`" if commands.empty?

      commands.map { |command| "`#{command}`" }.join(", ")
    end

    def start_command_summary(runtime_plan)
      command = runtime_plan.start_command
      command.present? ? "`#{command}`" : "`not auto-detected`"
    end

    def launch_command_for(runtime_plan)
      runtime_plan.start_command.presence || "YOUR_APP_START_COMMAND_HERE"
    end

    def missing_start_command_result(runtime_plan)
      {
        "status" => "skipped",
        "reason" => "app_start_command_unavailable",
        "summary" => "Paid could not determine an application start command for verification automatically.",
        "app_url" => runtime_plan.base_url
      }
    end

    def fallback_reason_sentence(fallback_result)
      return "" unless fallback_result.present?

      " If you do not write a result file, Paid will record `#{fallback_result["reason"]}` for this run."
    end

    def json_string_or_null(value)
      value.nil? ? "null" : JSON.generate(value)
    end
  end
end
