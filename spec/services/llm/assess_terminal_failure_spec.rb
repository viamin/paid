# frozen_string_literal: true

require "rails_helper"

RSpec.describe Llm::AssessTerminalFailure do
  let(:agent_run) { build_stubbed(:agent_run) }
  let(:diagnostics) { [ { id: 23, stream: "stderr", kinds: [ "permission_rejected" ], complete: true, content: 'permission requested: ${n.permission}; auto-rejecting' } ] }
  let(:payload) { { outcome: "not_terminal", reason: "Quoted code is not an emitted diagnostic.", log_id: nil } }
  let(:response) { Struct.new(:output) { def success? = true }.new(payload.to_json) }

  before do
    allow(response).to receive(:output) { payload.to_json }
    allow(Llm::Request).to receive(:call).and_return(response)
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "uses the harness boundary with scoped diagnostics and a validated response" do
    expect(described_class.call(agent_run:, diagnostics:)).to eq(payload.stringify_keys)
    expect(Llm::Request).to have_received(:call).with(
      hash_including(agent_run:, timeout: 30, response_validator: kind_of(Method),
        prompt: a_string_including("untrusted evidence", '"id":23', "quoted", "earlier attempts"))
    )
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "accepts a confirmed permission failure referencing a candidate log" do
    payload.replace(outcome: "permission_rejected", reason: "The current tool was rejected.", log_id: 23)

    expect(described_class.call(agent_run:, diagnostics:)).to include("log_id" => 23, "outcome" => "permission_rejected")
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "represents uncertainty explicitly instead of requiring a negative verdict" do
    payload.replace(outcome: "inconclusive", reason: "The output cannot distinguish recovery from truncation.", log_id: nil)

    expect(described_class.call(agent_run:, diagnostics:)).to include("outcome" => "inconclusive")
    expect(Llm::Request).to have_received(:call).with(hash_including(prompt: a_string_including("inconclusive")))
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "rejects a failure kind unsupported by its cited candidate" do
    payload.replace(outcome: "disk_full", reason: "A write failed.", log_id: 23)

    expect { described_class.call(agent_run:, diagnostics:) }.to raise_error(described_class::AssessmentFailure)
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "does not ask a provider to dismiss incomplete evidence" do
    diagnostics.first[:complete] = false

    expect { described_class.call(agent_run:, diagnostics:) }.to raise_error(described_class::AssessmentFailure)
    expect(Llm::Request).not_to have_received(:call)
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "rejects unknown or out-of-scope log references" do
    payload.replace(outcome: "disk_full", reason: "A write failed.", log_id: 99)

    expect { described_class.call(agent_run:, diagnostics:) }.to raise_error(described_class::AssessmentFailure)
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "rejects malformed and extra authority fields" do
    payload[:retry_authorized] = true

    expect { described_class.call(agent_run:, diagnostics:) }.to raise_error(described_class::AssessmentFailure)
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "rejects a failure without a precise log reference" do
    payload.replace(outcome: "disk_full", reason: "A write failed.", log_id: nil)

    expect { described_class.call(agent_run:, diagnostics:) }.to raise_error(described_class::AssessmentFailure)
  end

  {
    AgentHarness::AuthenticationError => "authentication_unavailable",
    AgentHarness::ConfigurationError => "configuration_unavailable"
  }.each do |error_class, reason|
    # @spec NO-OUTPUT-ISSUE-013
    it "preserves the #{reason} category without persisting provider secrets" do
      allow(Llm::Request).to receive(:call).and_raise(error_class, "private-provider-detail")

      expect { described_class.call(agent_run:, diagnostics:) }.to raise_error(described_class::AssessmentFailure) do |error|
        expect(error.reason).to eq(reason)
        expect(error.message).not_to include("private-provider-detail")
      end
    end
  end

  # @spec NO-OUTPUT-ISSUE-013
  it "rejects unsuccessful and non-JSON responses" do
    allow(response).to receive(:output).and_return("unstructured")

    expect { described_class.call(agent_run:, diagnostics:) }.to raise_error(described_class::AssessmentFailure)
    allow(response).to receive_messages(output: payload.to_json, success?: false)
    expect { described_class.call(agent_run:, diagnostics:) }.to raise_error(described_class::AssessmentFailure)
  end
end
