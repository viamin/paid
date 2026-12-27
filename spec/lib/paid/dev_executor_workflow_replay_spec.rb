# frozen_string_literal: true

require "rails_helper"
require "open3"
require "yaml"
require "temporalio/client"
require "temporalio/worker"
require "temporalio/worker/workflow_replayer"
require "temporalio/workflow_history"
require Rails.root.join("lib/paid/dev_executor_workflow_replay")

Rails.application.eager_load!

RSpec.describe Paid::DevExecutorWorkflowReplay, :no_db do
  let(:client) { instance_double(Temporalio::Client) }
  let(:handle) { instance_double(Temporalio::Client::WorkflowHandle) }
  let(:replayer) { instance_double(Temporalio::Worker::WorkflowReplayer) }
  let(:history) do
    Temporalio::WorkflowHistory.from_history_json(
      Rails.root.join("spec/fixtures/temporal/agent_execution_failure_history.json").read
    )
  end
  let(:execution) do
    instance_double(Temporalio::Client::WorkflowExecution,
      id: "agent-execution-fixture", run_id: "11111111-1111-4111-8111-111111111111",
      workflow_type: "AgentExecutionWorkflow", history_length: history.events.length)
  end
  let(:page) { Temporalio::Client::ListWorkflowPage.new(executions: [ execution ], next_page_token: "") }
  let(:result) { instance_double(Temporalio::Worker::WorkflowReplayer::ReplayResult, replay_failure: nil) }

  before do
    allow(client).to receive(:list_workflow_page).and_return(page)
    allow(client).to receive(:workflow_handle).with(execution.id, run_id: execution.run_id).and_return(handle)
    allow(handle).to receive_messages(fetch_history_events: history.events.each, describe: execution)
    allow(replayer).to receive(:replay_workflow).and_return(result)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "replays the exact open run and retains a payload-free history digest" do
    report = described_class.new(client:, replayer:).call

    expect(replayer).to have_received(:replay_workflow).with(history, raise_on_replay_failure: false)
    expect(report).to eq([ { workflow_id: execution.id, run_id: execution.run_id,
                           events: history.events.length, sha256: Digest::SHA256.hexdigest(history.to_history_json) } ])
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "accepts an empty stable open-execution inventory without replay commands" do
    allow(client).to receive(:list_workflow_page)
      .and_return(Temporalio::Client::ListWorkflowPage.new(executions: [], next_page_token: ""))

    expect(described_class.new(client:, replayer:).call).to eq([])
    expect(replayer).not_to have_received(:replay_workflow)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "defers on replay incompatibility" do
    allow(result).to receive(:replay_failure).and_return(StandardError.new("nondeterminism"))

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /replay failed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "refuses incomplete visibility pages" do
    allow(client).to receive(:list_workflow_page)
      .and_return(Temporalio::Client::ListWorkflowPage.new(executions: [ execution ], next_page_token: "more"))

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /inventory/)
    expect(replayer).not_to have_received(:replay_workflow)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "refuses an execution outside the supported workflow type" do
    allow(execution).to receive(:workflow_type).and_return("Workflows::GitHubPollWorkflow")

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /identity/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "refuses a changed execution inventory" do
    empty = Temporalio::Client::ListWorkflowPage.new(executions: [], next_page_token: "")
    allow(client).to receive(:list_workflow_page).and_return(page, empty)

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /inventory changed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "refuses history growth during qualification" do
    allow(execution).to receive(:history_length).and_return(history.events.length + 1)

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /history changed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "refuses a truncated history" do
    allow(handle).to receive(:fetch_history_events).and_return(history.events.drop(1).each)

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /history/)
    expect(replayer).not_to have_received(:replay_workflow)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "stops before replay when the event bound is exceeded" do
    stub_const("#{described_class}::MAX_EVENTS", 2)

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /history/)
    expect(replayer).not_to have_received(:replay_workflow)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "refuses duplicate visibility identities" do
    allow(client).to receive(:list_workflow_page)
      .and_return(Temporalio::Client::ListWorkflowPage.new(executions: [ execution, execution ], next_page_token: ""))

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /Duplicate/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects a history that exceeds its byte limit" do
    stub_const("#{described_class}::MAX_HISTORY_BYTES", 1)

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /history/)
    expect(replayer).not_to have_received(:replay_workflow)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects histories that exhaust the total byte budget" do
    stub_const("#{described_class}::MAX_TOTAL_BYTES", 1)

    expect { described_class.new(client:, replayer:).call }
      .to raise_error(described_class::Unavailable, /history/)
    expect(replayer).not_to have_received(:replay_workflow)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "uses the SDK workflow name and bounded read-only RPC options" do
    described_class.new(client:, replayer:).call

    expect(client).to have_received(:list_workflow_page).with(
      "WorkflowType = 'AgentExecutionWorkflow' AND ExecutionStatus = 'Running'",
      page_size: 33, rpc_options: have_attributes(timeout: 5, override_retry: false)
    ).twice
    expect(handle).to have_received(:fetch_history_events)
      .with(rpc_options: have_attributes(timeout: 5, override_retry: false))
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "propagates unavailable Temporal observations without declaring compatibility" do
    allow(client).to receive(:list_workflow_page).and_raise(IOError, "unavailable")

    expect { described_class.new(client:, replayer:).call }.to raise_error(IOError)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "uses the real SDK replayer for the saved legacy failure and cleanup history" do
    expect(described_class.new(client:).call.first).to include(events: history.events.length)
  end

  def run_preflight_with_registry(previous)
    code, status = Open3.capture2(
      { "PYTHONPATH" => Rails.root.join("bin/lib").to_s, "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", "-c", "from dev_executor_handoff import PREFLIGHT; print(PREFLIGHT)"
    )
    raise "Preflight source unavailable" unless status.success?

    script = <<~RUBY
      require #{Rails.root.join("config/environment").to_s.inspect}
      require "temporalio/client"
      ActiveRecord::Base.connection_pool.with_connection { |connection| connection.execute("SELECT 1") }
      Rails.define_singleton_method(:env) { ActiveSupport::EnvironmentInquirer.new("development") }
      client = Object.new
      client.define_singleton_method(:list_workflow_page) do |*args, **options|
        Temporalio::Client::ListWorkflowPage.new(executions: [], next_page_token: "")
      end
      Paid.define_singleton_method(:temporal_client) { client }
      #{code}
    RUBY
    Open3.capture2e(
      { "RAILS_ENV" => "test", "GOOD_JOB_EXECUTION_MODE" => "external", "GOOD_JOB_ENABLE_CRON" => "false",
        "GOOD_JOB_BOOTSTRAP_ON_START" => "false", "PAID_EXECUTOR_REPLAY_REQUIRED" => "true",
        "PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS" => previous },
      "bundle", "exec", "ruby", "-e", script
    )
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects another workflow's registry change at the production preflight boundary" do
    previous = YAML.safe_load(Rails.root.join("config/temporal_patch_guards.yml").read, aliases: false)
    previous.fetch("workflows").fetch("Workflows::GitHubPollWorkflow").values.first["introduced_on"] = "1900-01-01"

    output, status = run_preflight_with_registry(previous.to_yaml)
    expect(status.exitstatus).to eq(1), output
    expect(output).to include("Paid::DevExecutorWorkflowReplay::Unavailable", "registry")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects unrelated top-level registry changes at the production preflight boundary" do
    previous = YAML.safe_load(Rails.root.join("config/temporal_patch_guards.yml").read, aliases: false)
    previous["unrecognized_metadata"] = "old value"

    output, status = run_preflight_with_registry(previous.to_yaml)
    expect(status.exitstatus).to eq(1), output
    expect(output).to include("Paid::DevExecutorWorkflowReplay::Unavailable", "registry")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "allows AgentExecutionWorkflow-only registry changes at the production preflight boundary" do
    previous = YAML.safe_load(Rails.root.join("config/temporal_patch_guards.yml").read, aliases: false)
    previous.fetch("workflows").fetch("Workflows::AgentExecutionWorkflow").values.first["introduced_on"] = "1900-01-01"

    output, status = run_preflight_with_registry(previous.to_yaml)
    expect(status.success?).to be(true), output
    expect(output).to include('"workflow_replay":[]')
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects malformed or oversized registry input before replay" do
    current = Rails.root.join("config/temporal_patch_guards.yml").read

    [ "not a registry", "x" * 65_537, "workflows: [invalid" ].each do |previous|
      expect { described_class.verify_registry!(previous, current) }
        .to raise_error(described_class::Unavailable, /registry/)
    end
  end
end
