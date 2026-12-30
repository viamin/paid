# frozen_string_literal: true

require "json"
require "multi_json"

# Run in the isolated JSON 3 bundle documented beside this file, not Paid's
# operating bundle. These API checks do not qualify a Temporal SDK release.
# @spec TOOLCHAIN-PIN-056
RSpec.describe JSON do
  it "runs against the requested JSON 3.1 and MultiJson contracts" do
    expect(Gem::Requirement.new("~> 3.1")).to be_satisfied_by(Gem.loaded_specs.fetch("json").version)
    expect(Gem::Requirement.new(">= 1.21.2")).to be_satisfied_by(Gem.loaded_specs.fetch("multi_json").version)
  end

  it "rejects the SDK's positional parser options" do
    expect { described_class.parse('{"project_id":1}', {}) }.to raise_error(ArgumentError)
  end

  it "round-trips keyword options and preserves their effect" do
    encoded = described_class.generate({ "project_id" => 1 }, **{ space: " " })

    expect(encoded).to eq('{"project_id": 1}')
    expect(described_class.parse(encoded, **{ symbolize_names: true })).to eq(project_id: 1)
  end

  it "keeps object-addition tags as ordinary data" do
    tagged_class = Class.new do
      def self.json_create(*)
        raise "object addition must not run"
      end
    end
    stub_const("JSONAdditionProbe", tagged_class)

    expect(described_class.parse('{"json_class":"JSONAdditionProbe","raw":["unsafe"]}')).to eq(
      "json_class" => "JSONAdditionProbe", "raw" => [ "unsafe" ]
    )
  end

  it "forwards MultiJson parser options to JSON as keywords" do
    expect(MultiJson.load('{"project_id":1}', symbolize_keys: true)).to eq(project_id: 1)
  end
end
