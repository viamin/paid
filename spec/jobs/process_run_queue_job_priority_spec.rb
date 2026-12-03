# frozen_string_literal: true

require "rails_helper"

# @spec RAILS-CONTROL-PLANE-044
RSpec.describe ProcessRunQueueJob do
  include ActiveJob::TestHelper

  it "keeps feedback collection outside the dispatcher pool" do
    expect { HumanFeedbackCollectionJob.perform_later(123) }
      .to have_enqueued_job(HumanFeedbackCollectionJob).on_queue("low_priority")
  end

  context "with the native GoodJob adapter" do
    around do |example|
      classes = [ described_class, HumanFeedbackCollectionJob ]
      adapters = classes.to_h { |klass| [ klass, klass.queue_adapter ] }
      classes.each { |klass| klass.queue_adapter = GoodJob::Adapter.new(execution_mode: :external) }
      example.run
    ensure
      adapters.each { |klass, adapter| klass.queue_adapter = adapter }
    end

    it "orders dispatch ahead of an older persisted default-queue feedback job" do
      # Simulate feedback persisted before its queue was corrected.
      feedback = HumanFeedbackCollectionJob.set(queue: "default").perform_later(123)
      dispatcher = described_class.perform_later
      rows = GoodJob::Job.where(active_job_id: [ feedback.job_id, dispatcher.job_id ])
        .priority_ordered.schedule_ordered

      expect(rows.pluck(:active_job_id)).to eq([ dispatcher.job_id, feedback.job_id ])
      expect(rows.first.queue_name).to eq("default")
    end
  end
end
