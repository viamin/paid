# frozen_string_literal: true

module Runners
  # @spec AGENT-HARNESS-001
  class HarnessExecutionPlan
    Result = Struct.new(:command, :env, :preparation, :stdin_data, keyword_init: true)

    def initialize(runner:, prompt:, options: {}, provider_runtime: nil, project: nil)
      @runner = runner
      @prompt = prompt
      @options = options
      @explicit_provider_runtime = provider_runtime
      @project = project
    end

    def self.call(...)
      new(...).call
    end

    # Builds an execution plan for a runner identified by its app-level key
    # (e.g. "claude", "codex") without requiring a Runner model record.
    # Used for subscription-auth and standard runners that don't have a
    # per-user Runner entry.
    #
    # Container-executed runners are always externally sandboxed (the
    # agent Docker container is the sandbox), so this is passed through to
    # the harness provider so provider-specific nested sandbox mechanisms
    # (e.g. Codex bubblewrap) are bypassed automatically.
    #
    # @param runner_key [String] app-level runner key
    # @param prompt [String] the prompt to execute
    # @param options [Hash] options forwarded to the harness provider
    # @param provider_runtime [AgentHarness::ProviderRuntime, nil] optional pinned model/runtime
    # @return [Result] command, env, preparation, and optional stdin_data
    def self.for_runner_key(runner_key:, prompt:, options: {}, provider_runtime: nil)
      harness_key = RunnerSupport.harness_runner_key_for(runner_key).to_sym
      runner_instance = build_harness_provider(harness_key)
      kwargs = options.merge(prompt: prompt)
      kwargs[:provider_runtime] = provider_runtime if provider_runtime
      normalize_prompt_transport(
        Result.new(**runner_instance.plan_execution(**kwargs)),
        runner_key: harness_key,
        prompt: prompt
      )
    end

    def self.for_provider_key(provider_key:, prompt:, options: {}, provider_runtime: nil)
      for_runner_key(runner_key: provider_key, prompt: prompt, options: options, provider_runtime: provider_runtime)
    end

    def call
      kwargs = @options.merge(prompt: @prompt)
      runtime = runner_runtime
      kwargs[:provider_runtime] = runtime if runtime
      self.class.send(
        :normalize_prompt_transport,
        Result.new(**harness_provider.plan_execution(**kwargs)),
        runner_key: harness_provider_name,
        prompt: @prompt
      )
    end

    private

    def self.build_harness_provider(harness_key)
      klass = AgentHarness.provider_class(harness_key)
      config = AgentHarness.build_config(harness_key)
      config.externally_sandboxed = true

      klass.new(config: config)
    end
    private_class_method :build_harness_provider

    # The bounded diagnostics pin predates the harness's stdin transport
    # update. Keep the established container text boundary until that transport
    # is part of the released harness contract.
    # @spec LLM-ROUTING-006
    def self.normalize_prompt_transport(plan, runner_key:, prompt:)
      return plan if plan.stdin_data

      case runner_key.to_s
      when "codex"
        return plan unless plan.command.last == prompt

        with_stdin_prompt(plan, plan.command[0...-1] + [ "-" ], prompt)
      when "opencode"
        return plan unless plan.command.last == prompt && plan.command[-2] == "--"

        with_stdin_prompt(plan, plan.command[0...-2], prompt)
      else
        plan
      end
    end
    private_class_method :normalize_prompt_transport

    def self.with_stdin_prompt(plan, command, prompt)
      Result.new(command:, env: plan.env, preparation: plan.preparation, stdin_data: prompt)
    end
    private_class_method :with_stdin_prompt

    def harness_provider
      @harness_provider ||= self.class.send(:build_harness_provider, harness_provider_name)
    end

    def harness_provider_name
      RunnerSupport.harness_runner_key_for(@runner.runner_key).to_sym
    end

    def runner_runtime
      @explicit_provider_runtime || @runner.agent_harness_runner_runtime(project: @project)
    end
  end
end
