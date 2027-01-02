# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ci::WorkflowCommands do
  let(:workflow) do
    <<~YAML
      name: CI
      on: pull_request
      jobs:
        lint:
          runs-on: ubuntu-latest
          steps:
            - uses: actions/checkout@v4
            - run: bin/lint
        rspec:
          name: RSpec suite
          runs-on: ubuntu-latest
          steps:
            - run: bundle exec rspec spec/models
            - run: |
                set -euo pipefail
                bundle exec rspec spec/services
        shards:
          name: RSpec shard
          runs-on: ubuntu-latest
          steps:
            - run: bin/rspec-shard
    YAML
  end

  let(:files) { [ { path: ".github/workflows/ci.yml", content: workflow } ] }

  def commands_for(check_name, workflow_files: files)
    described_class.call(check_names: [ check_name ], workflow_files: workflow_files)[check_name]
  end

  # @spec FOCUSED-RUN-023
  it "names the commands the failing check's job runs" do
    expect(commands_for("lint"))
      .to eq(path: ".github/workflows/ci.yml", commands: [ "bin/lint" ])
  end

  # @spec FOCUSED-RUN-023
  it "matches a job by its declared name" do
    expect(commands_for("RSpec suite"))
      .to eq(path: ".github/workflows/ci.yml", commands: [ "bundle exec rspec spec/models" ])
  end

  # @spec FOCUSED-RUN-023
  it "matches a matrix check by its job name prefix" do
    expect(commands_for("RSpec shard (2/7)")[:commands]).to eq([ "bin/rspec-shard" ])
  end

  # @spec FOCUSED-RUN-023
  it "omits a multi-line script step because it is not one rerunnable command" do
    expect(commands_for("RSpec suite")[:commands]).not_to include(a_string_including("set -euo pipefail"))
  end

  # @spec FOCUSED-RUN-023
  it "resolves every requested check from one parsed workflow file" do
    resolved = described_class.call(check_names: [ "lint", "RSpec suite" ], workflow_files: files)

    expect(resolved.keys).to contain_exactly("lint", "RSpec suite")
    expect(resolved["lint"][:commands]).to eq([ "bin/lint" ])
  end

  # @spec FOCUSED-RUN-023
  it "returns no command for a check that no job runs" do
    expect(commands_for("mcp-write-tool-inventory")).to eq(path: nil, commands: [])
  end

  # @spec FOCUSED-RUN-023
  it "returns no command for a workflow file that is not valid YAML" do
    broken = [ { path: ".github/workflows/ci.yml", content: "jobs:\n  lint:\n   - [" } ]

    expect(commands_for("lint", workflow_files: broken)).to eq(path: nil, commands: [])
  end

  # @spec FOCUSED-RUN-023
  it "returns no command when the workflow file is unavailable" do
    expect(commands_for("lint", workflow_files: [])).to eq(path: nil, commands: [])
  end
end
