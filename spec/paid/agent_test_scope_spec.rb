# frozen_string_literal: true

require "spec_helper"
require_relative "../../lib/paid/agent_test_scope"

RSpec.describe Paid::AgentTestScope do # @spec QUALITY-LOOPS-012
  let(:suite) { %w[spec/a_spec.rb spec/b_spec.rb] }

  it "rejects full-suite execution in an agent even when every file is named explicitly" do
    expect { described_class.check!(agent_run_id: "123", selected_files: suite, suite_files: suite) }
      .to raise_error(ArgumentError, /Full-suite tests are reserved for CI/)
  end

  it "permits an explicit subset, including impacted tests" do
    expect { described_class.check!(agent_run_id: "123", selected_files: suite.take(1), suite_files: suite) }
      .not_to raise_error
  end

  it "preserves full-suite execution outside agent runs" do
    expect { described_class.check!(agent_run_id: nil, selected_files: suite, suite_files: suite) }
      .not_to raise_error
  end
end
