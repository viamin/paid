# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require_relative "../../scripts/lib/rspec_shards"

RSpec.describe Paid::RspecShards do
  let(:root) { Dir.mktmpdir("rspec-shards") }

  around do |example|
    example.run
  ensure
    FileUtils.remove_entry(root)
  end

  def write_spec(path, size = 10)
    FileUtils.mkdir_p(File.dirname(File.join(root, path)))
    File.write(File.join(root, path), "x" * size)
  end

  # @spec TEST-SUITE-001
  it "assigns every eligible file exactly once and excludes separate suites" do
    files = %w[spec/models/a_spec.rb spec/models/b_spec.rb spec/requests/c_spec.rb spec/lib/d_spec.rb]
    files.each_with_index { |path, i| write_spec(path, (i + 1) * 10) }
    write_spec("spec/system/browser_spec.rb")
    write_spec("spec/performance/query_spec.rb")
    write_spec("spec/support/helper.rb")

    shards = described_class.partition(root: root, count: 3)

    expect(shards.flatten.sort).to eq(files.sort)
    expect(shards.flatten.uniq).to eq(shards.flatten)
    expect(described_class.partition(root: root, count: 3)).to eq(shards)
  end

  # @spec TEST-SUITE-001
  it "does not concentrate all large files in one shard" do
    %w[a b c d].each { |name| write_spec("spec/#{name}_spec.rb", 100) }
    shards = described_class.partition(root: root, count: 2)
    expect(shards.map(&:size)).to eq([ 2, 2 ])
  end

  # @spec TEST-SUITE-002
  it "rejects nonpositive shard counts" do
    expect { described_class.partition(root: root, count: 0) }.to raise_error(ArgumentError)
    expect { described_class.partition(root: root, count: -1) }.to raise_error(ArgumentError)
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "uses the same weighted partition for provider inventory and local files" do
    inventory = {
      "spec/a_spec.rb" => 40, "spec/b_spec.rb" => 30,
      "spec/c_spec.rb" => 20, "spec/d_spec.rb" => 10
    }
    inventory.each { |path, size| write_spec(path, size) }

    expected = [ %w[spec/a_spec.rb spec/d_spec.rb], %w[spec/b_spec.rb spec/c_spec.rb] ]
    expect(described_class.partition_inventory(inventory: inventory, count: 2)).to eq(expected)
    expect(described_class.partition(root: root, count: 2)).to eq(expected)
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "does not depend on provider inventory enumeration order" do
    inventory = { "spec/c_spec.rb" => 20, "spec/b_spec.rb" => 20, "spec/a_spec.rb" => 20 }

    expect(described_class.partition_inventory(inventory: inventory, count: 2))
      .to eq([ %w[spec/a_spec.rb spec/c_spec.rb], %w[spec/b_spec.rb] ])
  end

  # @spec HOSTED-CI-EVIDENCE-004 @spec HOSTED-CI-EVIDENCE-005
  it "rejects noncanonical or ineligible provider inventory paths" do
    %w[../spec/a_spec.rb spec/../a_spec.rb spec//a_spec.rb /spec/a_spec.rb spec/system/a_spec.rb
       spec/performance/a_spec.rb spec/support/helper.rb].each do |path|
      expect { described_class.partition_inventory(inventory: { path => 10 }, count: 2) }
        .to raise_error(ArgumentError)
    end
  end

  # @spec HOSTED-CI-EVIDENCE-005
  it "rejects missing, negative or coerced provider blob sizes and invalid counts" do
    [ nil, -1, "10", 1.5 ].each do |size|
      expect { described_class.partition_inventory(inventory: { "spec/a_spec.rb" => size }, count: 2) }
        .to raise_error(ArgumentError)
    end
    [ 0, -1, "2", 1.5, nil ].each do |count|
      expect { described_class.partition_inventory(inventory: { "spec/a_spec.rb" => 10 }, count: count) }
        .to raise_error(ArgumentError)
    end
  end

  # @spec TEST-SUITE-002
  it "rejects an out-of-range index and an empty selected shard" do
    write_spec("spec/a_spec.rb")
    expect { described_class.select(root: root, count: 2, index: -1) }.to raise_error(ArgumentError)
    expect { described_class.select(root: root, count: 2, index: 2) }.to raise_error(ArgumentError)
    expect { described_class.select(root: root, count: 2, index: 1) }.to raise_error(ArgumentError, /empty/)
  end
end
