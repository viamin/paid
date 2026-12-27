# frozen_string_literal: true

require "rails_helper"
require "rake"
require "tmpdir"

RSpec.describe ExecutionAdmission::ProducerConformance do
  describe "the execution_admission:producer_conformance rake task" do
    before do
      Rails.application.load_tasks unless Rake::Task.task_defined?("execution_admission:producer_conformance")
    end

    # @spec EXECUTION-ADMISSION-010
    it "prints the conformance receipt for operators and pipelines" do
      expect { Rake.application.invoke_task("execution_admission:producer_conformance") }
        .to output(/"verdict": "conforming"/).to_stdout
    end
  end

  # @spec EXECUTION-ADMISSION-010
  it "reports every producer family and keeps strict activation unavailable" do
    receipt = described_class.call

    expect(receipt[:verdict]).to eq(:conforming)
    expect(receipt[:strict_activation_available]).to be(false)
    expect(receipt[:families].map { |family| family[:key] }).to eq(
      ExecutionAdmission::ProducerInventory.current.entries.map(&:key)
    )
  end

  # @spec EXECUTION-ADMISSION-010
  it "reports a container-creating path that no producer family registers" do
    Dir.mktmpdir do |directory|
      write_producer(directory, "app/services/rogue_producer.rb")

      receipt = conformance(directory).call

      expect(receipt[:unregistered_producers]).to eq([ "app/services/rogue_producer.rb" ])
      expect(receipt[:verdict]).to eq(:unregistered_producer)
    end
  end

  # @spec EXECUTION-ADMISSION-010
  it "accepts a container-creating path that a producer family registers" do
    Dir.mktmpdir do |directory|
      write_producer(directory, "app/services/registered_producer.rb")

      receipt = conformance(directory, paths: [ "app/services/registered_producer.rb" ]).call

      expect(receipt[:unregistered_producers]).to be_empty
      expect(receipt[:verdict]).to eq(:conforming)
    end
  end

  # @spec EXECUTION-ADMISSION-010
  it "reports a registered producer path that disappeared" do
    Dir.mktmpdir do |directory|
      receipt = conformance(directory, paths: [ "app/services/moved_producer.rb" ]).call

      expect(receipt[:source_drift]).to eq([ "app/services/moved_producer.rb" ])
      expect(receipt[:verdict]).to eq(:source_drift)
    end
  end

  # @spec EXECUTION-ADMISSION-010
  it "ignores a commented-out container creation" do
    Dir.mktmpdir do |directory|
      write_producer(directory, "app/services/commented_producer.rb", source: "# backend.create_container(config)\n")

      receipt = conformance(directory).call

      expect(receipt[:unregistered_producers]).to be_empty
      expect(receipt[:verdict]).to eq(:conforming)
    end
  end

  def conformance(directory, paths: [])
    inventory = ExecutionAdmission::ProducerInventory.new(entries: entries(paths), root: directory)
    described_class.new(inventory: inventory, root: directory)
  end

  def entries(paths)
    return [] if paths.empty?

    [ ExecutionAdmission::ProducerInventory::Entry.new(key: :producer, owner: "#6274", paths: paths,
      implementation: :implemented, source_verification: :source_tested,
      operating_verification: :not_run, availability: :registered) ]
  end

  def write_producer(directory, path, source: "backend.create_container(config)\n")
    full_path = File.join(directory, path)
    FileUtils.mkdir_p(File.dirname(full_path))
    File.write(full_path, source)
  end
end
