# frozen_string_literal: true

require "rails_helper"

RSpec.describe Llm::Request do
  let(:project) { create(:project) }
  let(:owner) { project.effective_owner }
  let(:runner) do
    create(:runner, user: owner, runner_key: "codex",
      tier_models: { "mid" => { "model_id" => "runner-mid", "provider_id" => 17 } })
  end
  let(:run) { create(:agent_run, project: project, runner: runner, final_runner: runner.routing_key) }
  let(:provider_class) { class_double(AgentHarness::Providers::Codex) }
  let(:provider) { instance_double(AgentHarness::Providers::Codex) }
  let(:response) { instance_double(AgentHarness::Response, success?: true, output: "ok") }
  let(:standalone_executor) { instance_double(Containers::StandaloneTextExecutor) }

  before do
    create(:llm_model, :openai, model_id: "runner-mid", tier: "mid")
    create(:llm_model, provider: "google", model_id: "gemini-mid", tier: "mid")
    create(:runner_credential, runner: runner, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:codex).and_return(provider_class)
    allow(provider_class).to receive(:new).and_return(provider)
    allow(provider).to receive_messages(supports_tool_control?: true, send_message: response)
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)
    allow(Containers::StandaloneTextExecutor).to receive(:new).and_return(standalone_executor)
    allow(standalone_executor).to receive(:close)
  end

  # @spec LLM-ROUTING-006
  it "passes the audit run to the isolated executor for resource enforcement" do
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    described_class.call(agent_run: run, prompt: "Assess", timeout: 30)

    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(hash_including(agent_run: run))
  end

  # @spec LLM-ROUTING-014 LLM-ROUTING-016
  it "keeps structural executor diagnostics in the request attempt trace" do
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(standalone_executor).to receive(:diagnostics).and_return(
      process_exit_code: -9, termination_signal: 9, oom_killed: true, memory_limit_bytes: 1_073_741_824,
      memory_baseline_bytes: 12_345, memory_observed_peak_anon_bytes: 900_000,
      memory_observed_peak_file_bytes: 80_000, memory_observed_peak_shmem_bytes: 7_000,
      command_bytes: 123, argv_bytes: 126, environment_bytes: 456, preparation_bytes: 456, stdin_bytes: 789,
      diagnostic_status: "available")
    allow(response).to receive(:success?).and_return(false)

    result = described_class.call(agent_run: run, prompt: "Assess", timeout: 30)

    expect(described_class.attempt_trace_for(result).fetch(:attempts).sole).to include(
      process_exit_code: -9, termination_signal: 9, oom_killed: true, memory_baseline_bytes: 12_345,
      memory_observed_peak_anon_bytes: 900_000, command_bytes: 123, argv_bytes: 126,
      environment_bytes: 456, preparation_bytes: 456, stdin_bytes: 789,
      diagnostic_status: "available")
  end

  # @spec LLM-ROUTING-001 LLM-ROUTING-003 LLM-ROUTING-005
  it "uses a disposable text container for a configured subscription" do
    owner.settings.update!(kb_chat_runner: runner.routing_key)
    allow(provider).to receive(:subscription_unset_vars).and_return([ "OPENAI_API_KEY" ])
    stub_const("ENV", ENV.to_hash.merge("ANTHROPIC_API_KEY" => "unrelated"))

    described_class.call(project: project, prompt: "Assess", timeout: 30)

    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: runner, timeout: 30, deadline: be_a(Numeric))
    )
    expect(provider).to have_received(:send_message).with(hash_including(prompt: "Assess",
      mode: :text, tools: :none, dangerous_mode: false,
      provider_runtime: an_object_having_attributes(unset_env: [ "OPENAI_API_KEY" ])
    ))
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
    expect(standalone_executor).to have_received(:close)
  end

  # @spec LLM-ROUTING-005 LLM-ROUTING-006
  it "uses a disposable executor instead of a stale run execution handle" do
    owner.settings.update!(kb_chat_runner: runner.routing_key)
    run.update_columns(container_id: "stale-run-container", runner_handle: {
      "runner_type" => "local_docker", "identifier" => "stale-run-container"
    })
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    expect(run).not_to receive(:execute_in_execution_environment)

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 30)).to eq(response)

    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: runner, timeout: 30, deadline: be_a(Numeric))
    )
  end

  # @spec LLM-ROUTING-006
  it "closes the disposable executor when provider execution is interrupted" do
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_raise(Interrupt)

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 30) }.to raise_error(Interrupt)

    expect(standalone_executor).to have_received(:close)
  end

  # @spec AUTO-MERGE-011 LLM-ROUTING-013
  it "identifies setup timeouts separately from provider execution" do
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(Runners::ResolveTierModel).to receive(:call).and_raise(AgentHarness::TimeoutError, "setup stalled")

    expect {
      described_class.call(agent_run: run, prompt: "Assess", timeout: 30)
    }.to raise_error(AgentHarness::TimeoutError) { |error|
      attempt = described_class.attempt_trace_for(error).fetch(:attempts).last
      expect(attempt).to include(phase: "setup", phase_elapsed_ms: include("setup" => be_a(Numeric)))
    }
    expect(provider).not_to have_received(:send_message)
  end

  # @spec AUTO-MERGE-011 LLM-ROUTING-013
  it "retains the provider failure phase after successful cleanup" do
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_raise(AgentHarness::TimeoutError, "provider stalled")

    expect {
      described_class.call(agent_run: run, prompt: "Assess", timeout: 30)
    }.to raise_error(AgentHarness::TimeoutError) { |error|
      attempt = described_class.attempt_trace_for(error).fetch(:attempts).last
      expect(attempt).to include(phase: "provider",
        phase_elapsed_ms: include("setup" => be_a(Numeric), "provider" => be_a(Numeric), "cleanup" => be_a(Numeric)))
    }
    expect(standalone_executor).to have_received(:close)
  end

  # @spec AUTO-MERGE-011 LLM-ROUTING-006
  it "preserves an interrupt when executor cleanup also fails" do
    interrupt = Interrupt.new("cancelled")
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_raise(interrupt)
    allow(standalone_executor).to receive(:close).and_raise(IOError, "cleanup unavailable")

    expect {
      described_class.call(agent_run: run, prompt: "Assess", timeout: 30)
    }.to raise_error { |error| expect(error).to equal(interrupt) }
    expect(standalone_executor).to have_received(:close)
  end

  # @spec LLM-ROUTING-013
  it "carries one candidate deadline across setup and provider execution" do
    now = 100.0
    clock = ->(_) { now }
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    described_class.call(agent_run: run, prompt: "Assess", timeout: 60, per_runner_timeout: 60, clock:)

    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: runner, timeout: 60, deadline: 160.0)
    )
  end

  # @spec LLM-ROUTING-013 AUTO-MERGE-011
  it "does not start provider work after model resolution exhausts the enclosing deadline" do
    now = 100.0
    clock = ->(_) { now }
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(Runners::ResolveTierModel).to receive(:call).and_wrap_original do |method, **options|
      result = method.call(**options)
      now = 120.0
      result
    end

    expect {
      described_class.call(agent_run: run, prompt: "Assess", timeout: 60, deadline: 120.0, clock:)
    }.to raise_error(AgentHarness::TimeoutError)

    expect(provider).not_to have_received(:send_message)
    expect(standalone_executor).to have_received(:close)
  end

  # @spec LLM-ROUTING-013 AUTO-MERGE-011
  it "passes only the budget remaining after model resolution to the provider" do
    now = 100.0
    clock = ->(_) { now }
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(Runners::ResolveTierModel).to receive(:call).and_wrap_original do |method, **options|
      result = method.call(**options)
      now = 110.0
      result
    end

    described_class.call(agent_run: run, prompt: "Assess", timeout: 60, deadline: 120.0, clock:)

    expect(provider).to have_received(:send_message).with(hash_including(timeout: 10.0))
  end

  # @spec LLM-ROUTING-013
  it "deducts model setup from an ordinary request's configured timeout" do
    now = 100.0
    clock = ->(_) { now }
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(Runners::ResolveTierModel).to receive(:call).and_wrap_original do |method, **options|
      result = method.call(**options)
      now = 110.0
      result
    end

    described_class.call(agent_run: run, prompt: "Assess", timeout: 30, clock:)

    expect(provider).to have_received(:send_message).with(hash_including(timeout: 20.0))
  end

  # @spec LLM-ROUTING-013
  it "does not start a fallback after the shared deadline is exhausted" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    now = 100.0
    clock = ->(_) { now }
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message) do
      now = 160.0
      raise AgentHarness::TimeoutError, "runner timed out"
    end

    expect do
      described_class.call(agent_run: run, prompt: "Assess", timeout: 60, per_runner_timeout: 60,
        fallback_runner_identifiers: [ fallback.routing_key ], clock:, cleanup_deadline: 168.0)
    end.to raise_error(AgentHarness::TimeoutError)

    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(runner: runner, deadline: 160.0, cleanup_deadline: 168.0)
    )
    expect(Containers::StandaloneTextExecutor).not_to have_received(:new).with(hash_including(runner: fallback))
  end

  # @spec LLM-ROUTING-001 LLM-ROUTING-002
  it "tries an authorized configured fallback after authentication fails" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    owner.settings.update!(kb_chat_runner: runner.routing_key, kb_chat_fallback_runners: [ fallback.routing_key ], fallback_enabled: true)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    attempts = 0
    allow(provider).to receive(:send_message) do
      attempts += 1
      raise AgentHarness::AuthenticationError, "Not logged in" if attempts == 1

      response
    end

    expect(described_class.call(project: project, prompt: "Assess", timeout: 30)).to eq(response)

    expect(provider).to have_received(:send_message).with(hash_including(prompt: "Assess")).twice
  end

  # @spec PARTIAL-CLOSEOUT-049
  it "tries an explicit audit fallback after the run's pinned runner fails" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    attempts = [ AgentHarness::TimeoutError.new("runner timed out"), response ]
    allow(provider).to receive(:send_message) do
      result = attempts.shift
      raise result if result.is_a?(Exception)

      result
    end

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      per_runner_timeout: 60, fallback_runner_identifiers: [ fallback.routing_key ])).to eq(response)

    expect(provider).to have_received(:send_message).with(hash_including(prompt: "Assess")).twice
    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: fallback, timeout: 60, deadline: be_a(Numeric))
    )
  end

  # @spec RUNNER-FALLBACK-016
  it "does not materialize an assessment fallback for a selected-only run" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    run.update!(external_metadata: { "runner_selection_mode" => "selected_only" })
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_raise(AgentHarness::TimeoutError, "primary timed out")

    expect do
      described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
        fallback_runner_identifiers: [ fallback.routing_key ])
    end.to raise_error(AgentHarness::TimeoutError)

    expect(Containers::StandaloneTextExecutor).not_to have_received(:new).with(hash_including(runner: fallback))
    expect(provider).to have_received(:send_message).once
  end

  # @spec RUNNER-FALLBACK-016
  it "rejects an explicit text runner that differs from a selected-only pin" do
    fallback = create(:runner, user: owner, runner_key: "gemini")
    run.update!(external_metadata: { "runner_selection_mode" => "selected_only" })

    expect do
      described_class.call(agent_run: run, runner: fallback.routing_key, prompt: "Assess", timeout: 30)
    end.to raise_error(AgentHarness::ConfigurationError, /selected-only/i)

    expect(Containers::StandaloneTextExecutor).not_to have_received(:new)
  end

  # @spec RUNNER-FALLBACK-016
  it "fails before choosing a default when a selected-only text runner was deleted" do
    run.update!(runner: nil, external_metadata: { "runner_selection_mode" => "selected_only" })
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    expect do
      described_class.call(agent_run: run, prompt: "Assess", timeout: 30)
    end.to raise_error(AgentHarness::ConfigurationError, /selected runner/i)

    expect(Containers::StandaloneTextExecutor).not_to have_received(:new)
  end

  # @spec PARTIAL-CLOSEOUT-058
  it "tries an authorized fallback after a transport-successful response fails the caller contract" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    malformed = instance_double(AgentHarness::Response, success?: true, output: "not json")
    allow(provider).to receive(:send_message).and_return(malformed, response)

    result = described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      per_runner_timeout: 60, fallback_runner_identifiers: [ fallback.routing_key ],
      response_validator: ->(candidate) { candidate.output == "ok" })

    expect(result).to eq(response)
    expect(provider).to have_received(:send_message).twice
  end

  # @spec PARTIAL-CLOSEOUT-058
  it "retains a malformed fallback after a timeout for bounded caller classification" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    malformed = instance_double(AgentHarness::Response, success?: true, output: "not json")
    attempts = [ AgentHarness::TimeoutError.new("runner timed out"), malformed ]
    allow(provider).to receive(:send_message) do
      attempt = attempts.shift
      raise attempt if attempt.is_a?(Exception)

      attempt
    end

    result = described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      per_runner_timeout: 60, fallback_runner_identifiers: [ fallback.routing_key ],
      response_validator: ->(candidate) { candidate.output == "ok" })

    expect(result).to eq(malformed)
    expect(provider).to have_received(:send_message).twice
  end

  # @spec LLM-ROUTING-008
  it "skips a pinned subscription without managed credentials and tries an authorized fallback" do
    project.account.runner_credentials.for_runner("codex").update_all(revoked_at: Time.current)
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 100,
      fallback_runner_identifiers: [ fallback.routing_key ])).to eq(response)
    expect(provider).to have_received(:send_message).once
    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: fallback, timeout: be_between(1, 100), deadline: be_a(Numeric))
    )
  end

  # @spec LLM-ROUTING-008
  it "reports a missing managed credential without provisioning a doomed container" do
    project.account.runner_credentials.for_runner("codex").update_all(revoked_at: Time.current)

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 100) }
      .to raise_error(AgentHarness::ConfigurationError, /managed subscription credential/)
    expect(Containers::StandaloneTextExecutor).not_to have_received(:new)
  end

  # @spec LLM-ROUTING-011 SUBSCRIPTION-RUNNER-AUTH-006
  it "does not reject an expired refreshable Codex credential before isolated recovery" do
    credential = project.account.runner_credentials.for_runner("codex").first
    credential.update!(token: file_fixture("codex_auth_valid.json").read, expires_at: 1.minute.ago)
    allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(true)
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 30)).to eq(response)
    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: runner, timeout: be_between(1, 30), deadline: be_a(Numeric))
    )
  end

  # @spec LLM-ROUTING-008
  it "uses the selected runner owner's managed credential when no account is supplied" do
    previous_account = Current.account
    previous_user = Current.user
    Current.account = nil
    Current.user = owner
    owner.settings.update!(kb_chat_runner: runner.routing_key)
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    expect(described_class.call(prompt: "Assess", timeout: 30)).to eq(response)
    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: owner.account, runner: runner, timeout: 30, deadline: be_a(Numeric))
    )
  ensure
    Current.account = previous_account
    Current.user = previous_user
  end

  # @spec LLM-ROUTING-009
  it "routes account-only background work through the account owner's text container" do
    account_owner = project.account.fallback_owner
    account_runner = create(:runner, user: account_owner, runner_key: "codex",
      tier_models: { "mid" => { "model_id" => "runner-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: account_runner, account: project.account)
    account_owner.settings.update!(kb_chat_runner: account_runner.routing_key)
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    expect(described_class.call(account: project.account, prompt: "Assess", timeout: 30)).to eq(response)

    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: account_runner, timeout: 30, deadline: be_a(Numeric))
    )
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec PARTIAL-CLOSEOUT-048 PARTIAL-CLOSEOUT-049
  it "surfaces a later fallback's permanent failure over an earlier transient failure" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    attempts = [
      AgentHarness::TimeoutError.new("runner timed out"),
      AgentHarness::AuthenticationError.new("Not logged in")
    ]
    allow(provider).to receive(:send_message) { raise attempts.shift }

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      fallback_runner_identifiers: [ fallback.routing_key ]) }
      .to raise_error(AgentHarness::AuthenticationError, "Not logged in")
  end

  # @spec PARTIAL-CLOSEOUT-048 PARTIAL-CLOSEOUT-049
  it "surfaces the pinned runner's permanent failure over a later fallback's transport failure" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    attempts = [
      AgentHarness::AuthenticationError.new("Not logged in"),
      AgentHarness::TimeoutError.new("runner timed out")
    ]
    allow(provider).to receive(:send_message) { raise attempts.shift }

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      fallback_runner_identifiers: [ fallback.routing_key ]) }
      .to raise_error(AgentHarness::AuthenticationError, "Not logged in")
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-059
  it "attaches the selected fallback timeout and every attempted route to the raised failure" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    failures = [ AgentHarness::TimeoutError.new("primary timeout"), AgentHarness::TimeoutError.new("fallback timeout") ]
    allow(provider).to receive(:send_message) { raise failures.shift }

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      per_runner_timeout: 60, fallback_runner_identifiers: [ fallback.routing_key ]) }
      .to raise_error(AgentHarness::TimeoutError, "fallback timeout") do |error|
        trace = described_class.attempt_trace_for(error)
        expect(trace.fetch(:selected_attempt_ordinal)).to eq(2)
        expect(trace.fetch(:attempts)).to include(
          a_hash_including(ordinal: 1, runner_id: runner.id, provider: "codex", model: "runner-mid", outcome: "timeout"),
          a_hash_including(ordinal: 2, runner_id: fallback.id, provider: "gemini", model: "gemini-mid", outcome: "timeout")
        )
      end
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-059
  it "retains the selected fallback trace for a frozen invalid response" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    malformed = Struct.new(:output) do
      def success? = true
    end.new("not json").freeze
    failures = [ AgentHarness::TimeoutError.new("primary timeout"), malformed ]
    allow(provider).to receive(:send_message) do
      result = failures.shift
      raise result if result.is_a?(Exception)

      result
    end

    result = described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      per_runner_timeout: 60, fallback_runner_identifiers: [ fallback.routing_key ],
      response_validator: ->(candidate) { candidate.output == "ok" })

    GC.start(full_mark: true, immediate_sweep: true)
    expect(result).to equal(malformed)
    expect(described_class.attempt_trace_for(result)).to include(selected_attempt_ordinal: 2)
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-059
  it "retains the selected fallback trace for a frozen timeout" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    failures = [ AgentHarness::TimeoutError.new("primary timeout"), AgentHarness::TimeoutError.new("fallback timeout").freeze ]
    allow(provider).to receive(:send_message) { raise failures.shift }

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      per_runner_timeout: 60, fallback_runner_identifiers: [ fallback.routing_key ]) }
      .to raise_error(AgentHarness::TimeoutError, "fallback timeout") do |error|
        GC.start(full_mark: true, immediate_sweep: true)
        expect(error).to be_frozen
        GC.start
        expect(described_class.attempt_trace_for(error)).to include(selected_attempt_ordinal: 2)
      end
  end

  # @spec LLM-ROUTING-012
  it "retains independent traces for equal frozen responses across garbage collection" do
    response_type = Struct.new(:output) do
      def success? = true
    end
    first = response_type.new("ok").freeze
    second = response_type.new("ok").freeze
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_return(first, second)

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 120, request_id: "first")).to equal(first)
    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 120, request_id: "second")).to equal(second)
    GC.start(full_mark: true, immediate_sweep: true)

    expect(first).to eql(second)
    expect(described_class.attempt_trace_for(first)).to include(request_id: "first")
    expect(described_class.attempt_trace_for(second)).to include(request_id: "second")
  end

  # @spec LLM-ROUTING-012
  it "retains distinct frozen String responses and their traces across garbage collection" do
    first = String.new("ok").freeze
    second = String.new("ok").freeze
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_return(first, second)

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 120, request_id: "first")).to equal(first)
    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 120, request_id: "second")).to equal(second)
    GC.start(full_mark: true, immediate_sweep: true)

    expect(described_class.attempt_trace_for(first)).to include(request_id: "first")
    expect(described_class.attempt_trace_for(second)).to include(request_id: "second")
  end

  # @spec LLM-ROUTING-012
  it "retains an interned frozen String response without defining a singleton class" do
    output = "interned provider response".freeze
    allow(provider).to receive_messages(subscription_unset_vars: [], send_message: output)

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 120, request_id: "interned")).to equal(output)
    GC.start(full_mark: true, immediate_sweep: true)

    expect(described_class.attempt_trace_for(output)).to include(request_id: "interned")
  end

  # @spec LLM-ROUTING-012
  it "preserves immediate provider values without requiring singleton classes" do
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_return(42, :ok, true)

    [ 42, :ok, true ].each do |value|
      expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 120)).to equal(value)
    end
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-059
  it "retains the earlier permanent failure as selected when a fallback times out" do
    fallback = create(:runner, user: owner, runner_key: "gemini",
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    failures = [ AgentHarness::AuthenticationError.new("primary authentication"), AgentHarness::TimeoutError.new("fallback timeout") ]
    allow(provider).to receive(:send_message) { raise failures.shift }

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      per_runner_timeout: 60, fallback_runner_identifiers: [ fallback.routing_key ]) }
      .to raise_error(AgentHarness::AuthenticationError, "primary authentication") do |error|
        trace = described_class.attempt_trace_for(error)
        expect(trace.fetch(:selected_attempt_ordinal)).to eq(1)
        expect(trace.fetch(:attempts)).to include(
          a_hash_including(ordinal: 1, outcome: "authentication_unavailable"),
          a_hash_including(ordinal: 2, outcome: "timeout")
        )
      end
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-059
  it "records an unavailable fallback as skipped without claiming it executed" do
    fallback = create(:runner, user: owner, runner_key: "gemini", enabled_for_agent_runs: false)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_raise(AgentHarness::TimeoutError, "primary timeout")

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      fallback_runner_identifiers: [ fallback.routing_key ]) }
      .to raise_error(AgentHarness::TimeoutError) do |error|
        trace = described_class.attempt_trace_for(error)
        expect(trace.fetch(:attempts)).to include(
          a_hash_including(runner_id: fallback.id, outcome: "skipped", skip_reason: "unavailable")
        )
      end
    expect(Containers::StandaloneTextExecutor).to have_received(:new).once
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-049
  it "preserves the primary timeout when a fallback cannot resolve a model" do
    fallback = create(:runner, user: owner, runner_key: "gemini")
    create(:runner_credential, runner: fallback, account: project.account)
    allow(AgentHarness).to receive(:provider_class).with(:gemini).and_return(provider_class)
    allow(Runners::ResolveTierModel).to receive(:call).and_call_original
    allow(Runners::ResolveTierModel).to receive(:call).with(hash_including(runner: fallback))
      .and_return(Runners::ResolveTierModel::Result.new(error: "No model", error_type: :missing_model))
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_raise(AgentHarness::TimeoutError, "primary timeout")

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      fallback_runner_identifiers: [ fallback.routing_key ]) }
      .to raise_error(AgentHarness::TimeoutError) do |error|
        trace = described_class.attempt_trace_for(error)
        expect(trace[:selected_attempt_ordinal]).to eq(1)
        expect(trace[:attempts].last).to include(runner_id: fallback.id, outcome: "skipped", skip_reason: "missing_model")
      end
    expect(provider).to have_received(:send_message).once
  end

  context "with a ZDR fallback before a non-ZDR fallback" do
    let(:zdr_runner) { create(:runner, user: owner, runner_key: "claude", zero_data_retention: true) }
    let(:last_runner) do
      create(:runner, user: owner, runner_key: "gemini",
        tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    end

    before do
      [ zdr_runner, last_runner ].each do |candidate|
        create(:runner_credential, runner: candidate, account: project.account)
        allow(AgentHarness).to receive(:provider_class).with(candidate.runner_key.to_sym).and_return(provider_class)
      end
      allow(provider).to receive(:subscription_unset_vars).and_return([])
    end

    # @spec MODEL-POLICY-024 PARTIAL-CLOSEOUT-049
    it "does not let a model-less ZDR fallback block a subsequent eligible runner" do
      allow(Runners::ResolveTierModel).to receive(:call).and_call_original
      allow(Runners::ResolveTierModel).to receive(:call).with(hash_including(runner: zdr_runner))
        .and_return(Runners::ResolveTierModel::Result.new(error: "No model", error_type: :missing_model))
      attempts = [ AgentHarness::TimeoutError.new("primary timeout"), response ]
      allow(provider).to receive(:send_message) do
        result = attempts.shift
        raise result if result.is_a?(Exception)

        result
      end

      result = described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
        fallback_runner_identifiers: [ zdr_runner.routing_key, last_runner.routing_key ])
      expect(result).to eq(response)
      expect(described_class.attempt_trace_for(result)[:attempts].pluck(:outcome)).to eq(%w[timeout skipped success])
      expect(Containers::StandaloneTextExecutor).not_to have_received(:new).with(hash_including(runner: zdr_runner))
    end

    # @spec MODEL-POLICY-024
    it "keeps the ZDR requirement once a fallback receives the prompt" do
      allow(Runners::ResolveTierModel).to receive(:call).and_call_original
      allow(Runners::ResolveTierModel).to receive(:call).with(hash_including(runner: zdr_runner))
        .and_return(Runners::ResolveTierModel::Result.new(model_id: "runner-mid"))
      allow(provider).to receive(:send_message).and_raise(AgentHarness::TimeoutError)

      expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
        fallback_runner_identifiers: [ zdr_runner.routing_key, last_runner.routing_key ]) }
        .to raise_error(AgentHarness::TimeoutError) do |error|
          trace = described_class.attempt_trace_for(error)
          expect(trace[:attempts].last).to include(runner_id: last_runner.id, outcome: "skipped", skip_reason: "privacy_policy")
        end
      expect(provider).to have_received(:send_message).twice
    end
  end

  # @spec LLM-ROUTING-002 PARTIAL-CLOSEOUT-049
  it "still reports missing model configuration for the primary runner" do
    allow(Runners::ResolveTierModel).to receive(:call)
      .and_return(Runners::ResolveTierModel::Result.new(error: "No model", error_type: :missing_model))

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120) }
      .to raise_error(AgentHarness::ConfigurationError, /No model/)
    expect(provider).not_to have_received(:send_message)
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-059
  it "attaches a skipped missing-managed-credential route to its configuration failure" do
    allow(Runners::ManagedCredentialLifecycle).to receive(:credential_for).and_return(nil)

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120) }
      .to raise_error(AgentHarness::ConfigurationError, /No managed subscription credential/) do |error|
        trace = described_class.attempt_trace_for(error)
        expect(trace[:selected_attempt_ordinal]).to be_nil
        expect(trace.fetch(:attempts)).to include(
          a_hash_including(runner_id: runner.id, outcome: "skipped", skip_reason: "missing_managed_credential")
        )
      end
    expect(Containers::StandaloneTextExecutor).not_to have_received(:new)
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-059
  it "attaches a skipped policy-denied route to its configuration failure" do
    run.update!(external_metadata: run.external_metadata.merge("zdr_required" => true))

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120) }
      .to raise_error(AgentHarness::ConfigurationError, /zero data retention policy/) do |error|
        trace = described_class.attempt_trace_for(error)
        expect(trace[:selected_attempt_ordinal]).to be_nil
        expect(trace.fetch(:attempts)).to include(
          a_hash_including(runner_id: runner.id, outcome: "skipped", skip_reason: "privacy_policy")
        )
      end
    expect(Containers::StandaloneTextExecutor).not_to have_received(:new)
  end

  # @spec LLM-ROUTING-012 PARTIAL-CLOSEOUT-059
  it "attaches an empty trace when no owned configured route remains" do
    owner.settings.update!(kb_chat_runner: runner.routing_key)
    runner.update!(discarded_at: Time.current)

    expect { described_class.call(project: project, prompt: "Assess", timeout: 120) }
      .to raise_error(AgentHarness::ConfigurationError, /No eligible configured runner/) do |error|
        expect(described_class.attempt_trace_for(error)).to eq(attempts: [])
      end
    expect(Containers::StandaloneTextExecutor).not_to have_received(:new)
  end

  # @spec PARTIAL-CLOSEOUT-049
  it "fails with a timeout when the overall budget leaves no time for a candidate" do
    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 0) }
      .to raise_error(AgentHarness::TimeoutError, /timeout exhausted/) do |error|
        trace = described_class.attempt_trace_for(error)
        expect(trace.fetch(:attempts)).to include(a_hash_including(outcome: "skipped", skip_reason: "deadline_exhausted"))
        expect(trace[:selected_attempt_ordinal]).to be_nil
      end
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec PARTIAL-CLOSEOUT-049
  it "preserves a transient failure when a later fallback is unavailable" do
    fallback = create(:runner, user: owner, runner_key: "gemini", enabled_for_agent_runs: false)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message)
      .and_raise(AgentHarness::TimeoutError, "runner timed out")

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      fallback_runner_identifiers: [ fallback.routing_key ]) }
      .to raise_error(AgentHarness::TimeoutError, "runner timed out")
  end

  # @spec PARTIAL-CLOSEOUT-049
  it "keeps an unsuccessful response retryable when a later fallback is unavailable" do
    fallback = create(:runner, user: owner, runner_key: "gemini", enabled_for_agent_runs: false)
    failed_response = instance_double(AgentHarness::Response, success?: false)
    allow(provider).to receive_messages(subscription_unset_vars: [], send_message: failed_response)

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      fallback_runner_identifiers: [ fallback.routing_key ])).to eq(failed_response)
  end

  # @spec PARTIAL-CLOSEOUT-049
  it "does not use a fallback runner owned by another account" do
    foreign_runner = create(:runner, user: create(:user), runner_key: "gemini")
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message)
      .and_raise(AgentHarness::TimeoutError, "runner timed out")

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 120,
      per_runner_timeout: 60, fallback_runner_identifiers: [ foreign_runner.routing_key ]) }
      .to raise_error(AgentHarness::TimeoutError)
    expect(provider).to have_received(:send_message).once
    expect(Containers::StandaloneTextExecutor).to have_received(:new).once
  end

  # @spec LLM-ROUTING-001 MODEL-POLICY-024
  it "does not let a ZDR fallback disqualify the non-ZDR primary" do
    fallback = create(:runner, user: owner, runner_key: "gemini", zero_data_retention: true,
      tier_models: { "mid" => { "model_id" => "gemini-mid", "provider_id" => 17 } })
    owner.settings.update!(kb_chat_runner: runner.routing_key,
      kb_chat_fallback_runners: [ fallback.routing_key ], fallback_enabled: true)
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    expect(described_class.call(project: project, prompt: "Assess", timeout: 30)).to eq(response)

    expect(provider).to have_received(:send_message).with(hash_including(prompt: "Assess")).once
  end

  # @spec MODEL-POLICY-024
  it "preserves a snapshotted ZDR requirement after the runner declaration is disabled" do
    run.update!(external_metadata: run.external_metadata.merge("zdr_required" => true))

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 30) }
      .to raise_error(AgentHarness::ConfigurationError, /zero data retention policy/)
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec LLM-ROUTING-002
  it "honors disabled automatic fallback" do
    owner.settings.update!(kb_chat_runner: runner.routing_key, fallback_enabled: false)
    allow(provider).to receive(:subscription_unset_vars).and_return([])
    allow(provider).to receive(:send_message).and_raise(AgentHarness::AuthenticationError, "Not logged in")

    expect { described_class.call(project: project, prompt: "Assess", timeout: 30) }
      .to raise_error(AgentHarness::AuthenticationError, "Not logged in")
    expect(provider).to have_received(:send_message).once
  end

  # @spec LLM-ROUTING-002
  it "rejects an actor from another account" do
    other = create(:user)

    expect { described_class.call(account: project.account, user: other, prompt: "Assess", timeout: 30) }
      .to raise_error(AgentHarness::ConfigurationError, /No owning user/)
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec LLM-ROUTING-002
  it "honors project exclusions instead of using the configured model" do
    project.update!(model_preferences: { "excluded_model_ids" => [ "runner-mid" ] })

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 30) }
      .to raise_error(AgentHarness::ConfigurationError, /policy/)
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec LLM-ROUTING-002
  it "honors project tier limits when selecting a catalog default" do
    runner.update!(tier_models: {}, tier_model_ids: {})
    create(:llm_model, :openai, tier: "mid")
    project.update!(model_preferences: { "max_tier" => "low" })
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 30) }
      .to raise_error(AgentHarness::ConfigurationError, /policy/)
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec LLM-ROUTING-007
  it "skips an API runner whose credential-specific circuit is open" do
    credential = create(:runner_api_key, user: owner, api_service_type: "openai")
    runner.update!(auth_type: "api_key", provider_api_key: credential)
    owner.settings.update!(kb_chat_runner: runner.routing_key, fallback_enabled: false)
    create(:runner_state, :circuit_open, user: owner, runner_name: runner.state_key)

    expect { described_class.call(project: project, prompt: "Assess", timeout: 30) }
      .to raise_error(AgentHarness::ConfigurationError, /No eligible/)
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec LLM-ROUTING-005
  it "uses the isolated route when the driver cannot disable tools" do
    allow(provider).to receive_messages(supports_tool_control?: false, subscription_unset_vars: [])

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 30)).to eq(response)
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
    expect(provider).to have_received(:send_message).with(hash_including(prompt: "Assess"))
    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: runner, timeout: 30, deadline: be_a(Numeric))
    )
  end

  # @spec LLM-ROUTING-005
  it "uses a disposable text container when an API runner cannot disable CLI tools" do
    credential = create(:runner_api_key, user: owner, api_service_type: "openai")
    runner.update!(auth_type: "api_key", provider_api_key: credential)
    allow(provider).to receive_messages(supports_tool_control?: false,
      api_key_env_var_names: [ "OPENAI_API_KEY" ], api_key_unset_vars: [])
    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 30)).to eq(response)

    expect(Containers::StandaloneTextExecutor).to have_received(:new).with(
      hash_including(account: project.account, runner: runner, timeout: 30, deadline: be_a(Numeric))
    )
    expect(provider).to have_received(:send_message).with(hash_including(prompt: "Assess"))
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec MODEL-POLICY-016
  it "isolates OpenRouter requests that require ZDR" do
    credential = create(:runner_api_key, user: owner, api_service_type: "openrouter")
    selected = create(:runner, :api_key, user: owner, runner_key: "opencode", provider_api_key: credential,
      zero_data_retention: true,
      config: { "opencode" => { "api_provider" => "openrouter", "model" => "meta-llama/llama-4-maverick" } })
    owner.settings.update!(kb_chat_runner: selected.routing_key, fallback_enabled: false)
    allow(AgentHarness).to receive(:provider_class).with(:opencode).and_return(provider_class)
    allow(provider).to receive_messages(api_key_env_var_names: [ "OPENROUTER_API_KEY" ], api_key_unset_vars: [])

    expect(described_class.call(project: project, prompt: "Assess", timeout: 30)).to eq(response)
    expect(provider).to have_received(:send_message).with(hash_including(
      provider_runtime: an_object_having_attributes(
        api_provider: "openrouter",
        privacy_routing: { data_collection: "deny", zdr: true }
      )
    ))
  end

  # @spec MODEL-POLICY-015
  it "preserves restricted-project ZDR when the selected runner declaration is off" do
    project.update!(data_classification: "restricted")
    credential = create(:runner_api_key, user: owner, api_service_type: "openrouter")
    selected = create(:runner, :api_key, user: owner, runner_key: "opencode", provider_api_key: credential,
      config: { "opencode" => { "api_provider" => "openrouter", "model" => "meta-llama/llama-4-maverick" } })
    owner.settings.update!(kb_chat_runner: selected.routing_key, fallback_enabled: false)
    allow(AgentHarness).to receive(:provider_class).with(:opencode).and_return(provider_class)
    allow(provider).to receive_messages(api_key_env_var_names: [ "OPENROUTER_API_KEY" ], api_key_unset_vars: [])

    expect(described_class.call(project: project, prompt: "Assess", timeout: 30)).to eq(response)
    expect(provider).to have_received(:send_message).with(hash_including(
      provider_runtime: an_object_having_attributes(
        api_provider: "openrouter",
        privacy_routing: { data_collection: "deny", zdr: true }
      )
    ))
  end

  # @spec LLM-ROUTING-003 LLM-ROUTING-005 PARTIAL-CLOSEOUT-031
  it "uses the selected API credential in isolated requests" do
    credential = create(:runner_api_key, user: owner, api_service_type: "openai")
    runner.update!(auth_type: "api_key", provider_api_key: credential)
    allow(provider).to receive_messages(api_key_env_var_names: [ "OPENAI_API_KEY" ], api_key_unset_vars: [])

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 30)).to eq(response)

    expect(provider).to have_received(:send_message).with(hash_including(
      mode: :text,
      provider_runtime: an_object_having_attributes(env: hash_including("OPENAI_API_KEY" => credential.api_key))
    ))
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec LLM-ROUTING-001 LLM-ROUTING-003
  it "preserves a direct-outbound runner's upstream model and endpoint" do
    credential = create(:runner_api_key, user: owner, api_service_type: "deepseek")
    selected = create(:runner, :api_key, user: owner, runner_key: "opencode", provider_api_key: credential,
      config: { "opencode" => { "api_provider" => "deepseek", "model" => "deepseek-chat" } })
    owner.settings.update!(kb_chat_runner: selected.routing_key, fallback_enabled: false)
    allow(AgentHarness).to receive(:provider_class).with(:opencode).and_return(provider_class)
    allow(provider).to receive_messages(api_key_env_var_names: [ "DEEPSEEK_API_KEY" ], api_key_unset_vars: [])

    expect(described_class.call(project: project, prompt: "Assess", timeout: 30)).to eq(response)
    expect(provider).to have_received(:send_message).with(hash_including(
      provider_runtime: an_object_having_attributes(model: "deepseek/deepseek-chat",
        env: hash_including("OPENAI_BASE_URL" => "https://api.deepseek.com/v1"))
    ))
    expect(AgentHarness.conductor).not_to have_received(:execute_direct)
  end

  # @spec PARTIAL-CLOSEOUT-031
  it "provisions managed subscription credentials through the disposable executor" do
    allow(provider).to receive(:subscription_unset_vars).and_return([])

    expect(described_class.call(agent_run: run, prompt: "Assess", timeout: 30)).to eq(response)
    expect(provider).to have_received(:send_message)
  end

  # @spec PARTIAL-CLOSEOUT-031
  it "does not fall through to a host API key when the runner's key is missing" do
    credential = create(:runner_api_key, user: owner, api_service_type: "openai")
    runner.update!(auth_type: "api_key", provider_api_key: credential)
    credential.update_column(:api_key, "")

    expect { described_class.call(agent_run: run, prompt: "Assess", timeout: 30) }
      .to raise_error(AgentHarness::ConfigurationError, /missing its API credential/)
    expect(provider).not_to have_received(:send_message)
  end

  # @spec LLM-ROUTING-001
  it "does not hardcode vendors in application text operations" do
    adapter_files = %w[app/services/chat_sessions/build_llm_client.rb]
    offenders = Dir[Rails.root.join("app/{services,temporal}/**/*.rb").to_s].filter_map do |path|
      next if adapter_files.any? { |adapter| path.end_with?(adapter) }

      path if File.read(path).match?(/provider: :(?:claude|anthropic|openai)\b|(?:DEFAULT_MODEL|MODEL|MODEL_VERSION) = "claude/)
    end

    expect(offenders).to be_empty
  end

  # @spec LLM-ROUTING-001 LLM-ROUTING-002
  it "does not enter the harness's implicit provider fallback from application code" do
    offenders = Dir[Rails.root.join("app/{services,temporal}/**/*.rb").to_s].select do |path|
      File.read(path).match?(/AgentHarness\.send_message\(/)
    end

    expect(offenders).to be_empty
  end
end
