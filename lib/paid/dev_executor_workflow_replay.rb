# frozen_string_literal: true

require "digest"
require "timeout"
require "yaml"
require "temporalio/client"
require "temporalio/worker"
require "temporalio/worker/workflow_replayer"
require "temporalio/workflow_history"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016
  class DevExecutorWorkflowReplay
    class Unavailable < StandardError; end

    WORKFLOW_TYPE = "AgentExecutionWorkflow"
    MAX_EXECUTIONS = 32
    MAX_EVENTS = 10_000
    MAX_HISTORY_BYTES = 16 * 1024 * 1024
    MAX_TOTAL_BYTES = 64 * 1024 * 1024

    def self.verify_registry!(previous, current)
      outside_agent = [ previous, current ].map do |source|
        raise Unavailable, "Workflow registry exceeds its qualification bound" unless source.is_a?(String) && source.bytesize <= 65_536

        data = YAML.safe_load(source, aliases: false)
        unless data.is_a?(Hash) && data["workflows"].is_a?(Hash) &&
            data["workflows"]["Workflows::AgentExecutionWorkflow"].is_a?(Hash)
          raise Unavailable, "Workflow registry shape is unsupported"
        end
        [ data.except("workflows"), data.fetch("workflows").except("Workflows::AgentExecutionWorkflow") ]
      end
      raise Unavailable, "Workflow registry changed outside AgentExecutionWorkflow" unless outside_agent.first == outside_agent.last

      true
    rescue Psych::Exception
      raise Unavailable, "Workflow registry is invalid"
    end

    def initialize(client: Paid.temporal_client, replayer: nil)
      @client = client
      @replayer = replayer
      @total_bytes = 0
    end

    def call
      Timeout.timeout(45, Unavailable, "Workflow replay qualification exceeded its deadline") do
        original = inventory
        report = original.map { |identity| replay(identity) }
        raise Unavailable, "Workflow inventory changed during replay" unless inventory == original

        report.each do |row|
          observed = @client.workflow_handle(row[:workflow_id], run_id: row[:run_id]).describe(rpc_options:)
          unless observed.id == row[:workflow_id] && observed.run_id == row[:run_id] && observed.history_length == row[:events]
            raise Unavailable, "Workflow history changed during replay"
          end
        end
        report
      end
    end

    private

    def rpc_options
      Temporalio::Client::RPCOptions.new(timeout: 5, override_retry: false)
    end

    def inventory
      actual_type = Temporalio::Workflow::Definition::Info.from_class(Workflows::AgentExecutionWorkflow).name
      raise Unavailable, "Unsupported workflow identity" unless actual_type == WORKFLOW_TYPE

      page = @client.list_workflow_page(
        "WorkflowType = '#{WORKFLOW_TYPE}' AND ExecutionStatus = 'Running'",
        page_size: MAX_EXECUTIONS + 1, rpc_options:
      )
      if page.executions.length > MAX_EXECUTIONS || page.next_page_token.to_s.present?
        raise Unavailable, "Workflow inventory exceeds its qualification bound"
      end

      identities = page.executions.map do |execution|
        unless execution.workflow_type == WORKFLOW_TYPE && execution.id.is_a?(String) &&
            execution.id.present? && execution.id.bytesize <= 1000 &&
            execution.run_id.is_a?(String) && execution.run_id.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/)
          raise Unavailable, "Unknown workflow execution identity"
        end
        [ execution.id, execution.run_id ]
      end
      raise Unavailable, "Duplicate workflow execution identity" unless identities.uniq.length == identities.length

      identities.sort
    end

    def replay(identity)
      handle = @client.workflow_handle(identity.first, run_id: identity.last)
      bytes = 0
      events = []
      handle.fetch_history_events(rpc_options:).each do |event|
        size = Temporalio::Api::History::V1::HistoryEvent.encode(event).bytesize
        bytes += size
        @total_bytes += size
        if events.length >= MAX_EVENTS || bytes > MAX_HISTORY_BYTES || @total_bytes > MAX_TOTAL_BYTES ||
            event.event_id != events.length + 1
          raise Unavailable, "Workflow history exceeds its qualification bound or is incomplete"
        end
        events << event
      end
      unless events.first&.workflow_execution_started_event_attributes&.workflow_type&.name == WORKFLOW_TYPE
        raise Unavailable, "Workflow history has no matching start event"
      end

      history = Temporalio::WorkflowHistory.new(events)
      result = replayer.replay_workflow(history, raise_on_replay_failure: false)
      raise Unavailable, "Workflow replay failed" if result.replay_failure

      { workflow_id: identity.first, run_id: identity.last, events: events.length,
        sha256: Digest::SHA256.hexdigest(history.to_history_json) }
    end

    def replayer
      @replayer ||= Temporalio::Worker::WorkflowReplayer.new(
        workflows: [ Workflows::AgentExecutionWorkflow ], data_converter: Paid::TemporalDataConverter.new,
        logger: Logger.new(nil), workflow_failure_exception_types: [ Exception ]
      )
    end
  end
end
