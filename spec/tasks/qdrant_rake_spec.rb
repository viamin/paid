# frozen_string_literal: true

require "rails_helper"
require "rake"

# rubocop:disable RSpec/DescribeClass
RSpec.describe "qdrant:check" do
  let(:task) { Rake::Task["qdrant:check"] }
  let(:qdrant_client) { instance_double(QdrantClient) }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("qdrant:check")
    task.reenable

    allow(Paid).to receive_messages(qdrant_client: qdrant_client, qdrant_url: "http://localhost:6333")
  end

  context "when Qdrant is reachable" do
    before { allow(qdrant_client).to receive(:healthy?).and_return(true) }

    it "prints a success message" do
      expect { task.invoke }.to output(/Qdrant is reachable/).to_stdout
    end
  end

  context "when Qdrant is unreachable" do
    before { allow(qdrant_client).to receive(:healthy?).and_return(false) }

    it "exits with non-zero status" do
      # Wrap in an output matcher so abort's stderr message is captured instead
      # of leaking into the rspec output.
      expect {
        expect { task.invoke }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
      }.to output.to_stderr
    end

    it "prints a warning message" do
      expect {
        begin
          task.invoke
        rescue SystemExit
          # expected — abort raises SystemExit after printing
        end
      }.to output(/WARNING.*not responding/).to_stderr
    end

    # @spec CONTAINER-RUNTIME-072
    it "suggests starting Qdrant through the guarded Compose entry point" do
      expect {
        begin
          task.invoke
        rescue SystemExit
          # expected
        end
      }.to output(/bin\/dev-compose up qdrant/).to_stderr
    end
  end
end
# rubocop:enable RSpec/DescribeClass
