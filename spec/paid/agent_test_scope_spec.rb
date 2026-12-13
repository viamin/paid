# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require_relative "../../lib/paid/agent_test_scope"

RSpec.describe Paid::AgentTestScope do # @spec QUALITY-LOOPS-013
  let(:suite) { %w[spec/a_spec.rb spec/b_spec.rb] }

  it "rejects full-suite execution in an agent even when every file is named explicitly" do
    expect { described_class.check!(agent_run_id: "123", selected_files: suite, suite_files: suite) }
      .to raise_error(ArgumentError, /Full-suite tests are reserved for CI/)
  end

  it "permits an explicit subset, including impacted tests" do
    expect { described_class.check!(agent_run_id: "123", selected_files: suite.take(1), suite_files: suite) }
      .not_to raise_error
  end

  it "permits an actual example subset after loading every spec file" do
    expect { described_class.check!(agent_run_id: "123", selected_files: suite, suite_files: suite,
      selected_example_count: 1, total_example_count: 2) }.not_to raise_error
  end

  it "rejects an example filter that still selects the entire suite" do
    expect { described_class.check!(agent_run_id: "123", selected_files: suite, suite_files: suite,
      selected_example_count: 2, total_example_count: 2) }.to raise_error(ArgumentError, /Full-suite/)
  end

  it "preserves full-suite execution outside agent runs" do
    expect { described_class.check!(agent_run_id: nil, selected_files: suite, suite_files: suite) }
      .not_to raise_error
  end

  context "with RSpec integration" do # @spec QUALITY-LOOPS-013
    def run_scope_fixture(mode)
      script = <<~'SCRIPT'
        require "rspec/core"
        root, mode = ARGV
        RSpec.configuration.define_singleton_method(:files_to_run) { Dir.glob(File.join(root, "spec/**/*_spec.rb")) }
        if mode == "selected" || mode == "all"
          RSpec.configure { |config| config.filter_run_including(full_description: mode == "selected" ? /selected example/ : /.*/) }
        end
        Object.const_set(:Mutant, Module.new) if %w[discovery mutant_all].include?(mode)
        require File.join(root, "spec/spec_helper")
        RSpec.configuration.example_status_persistence_file_path = nil
        if mode == "discovery"
          puts "discovery completed"
          exit 0
        end
        RSpec.describe "scope fixture" do
          it("selected example") { puts "selected example executed" }
          it("other example") { puts "other example executed" }
        end
        runner = RSpec::Core::Runner.new(RSpec::Core::ConfigurationOptions.new([]))
        exit runner.run_specs(RSpec.world.ordered_example_groups)
      SCRIPT
      Open3.capture3({ "AGENT_RUN_ID" => "scope-fixture", "COVERAGE" => "false",
        "RSPEC_IMPACT_COLLECT" => nil, "RSPEC_IMPACT_RECORD_EXECUTION" => nil,
        "RSPEC_IMPACT_EXECUTION_RECEIPT" => nil, "RSPEC_IMPACT_EXECUTION_ROOT" => nil },
        RbConfig.ruby, "-e", script, File.expand_path("../..", __dir__), mode)
    end

    it "permits a global example filter that selects a subset" do
      output, error, status = run_scope_fixture("selected")

      expect(status).to be_success, output + error
      expect(output).to include("selected example executed")
      expect(output).not_to include("other example executed")
    end

    it "rejects a filter matching every example before executing any" do
      output, error, status = run_scope_fixture("all")

      expect(status).not_to be_success
      expect(output + error).to include("Full-suite tests are reserved for CI")
      expect(output).not_to include("example executed")
    end

    it "still rejects full-suite execution after mutation discovery" do
      output, error, status = run_scope_fixture("mutant_all")

      expect(status).not_to be_success
      expect(output + error).to include("Full-suite tests are reserved for CI")
      expect(output).not_to include("example executed")
    end

    it "allows mutation discovery to load the bootstrap" do
      output, error, status = run_scope_fixture("discovery")

      expect(status).to be_success, output + error
      expect(output).to include("discovery completed")
    end
  end
end
