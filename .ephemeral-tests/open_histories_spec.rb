# frozen_string_literal: true

require "rails_helper"
require "temporalio/worker/workflow_replayer"
require "temporalio/workflow_history"

Rails.application.eager_load!

RSpec.describe Workflows::AgentExecutionWorkflow, :no_db do
  Dir.glob(File.join(__dir__, "open_histories/*.json")).sort.each do |path|
    # @spec TEMPORAL-ORCHESTRATION-033
    it "replays captured execution #{File.basename(path, '.json')}" do
      history = Temporalio::WorkflowHistory.from_history_json(File.read(path))
      result = Temporalio::Worker::WorkflowReplayer.new(
        workflows: [ described_class ], data_converter: Paid::TemporalDataConverter.new,
        logger: Logger.new(nil), workflow_failure_exception_types: [ Exception ]
      ).replay_workflow(history, raise_on_replay_failure: false)
      expect(result.replay_failure).to be_nil, result.replay_failure&.message
    end
  end
end
