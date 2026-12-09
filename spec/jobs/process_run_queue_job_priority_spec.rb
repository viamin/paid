# frozen_string_literal: true

require "rails_helper"

# @spec RAILS-CONTROL-PLANE-044
RSpec.describe ProcessRunQueueJob do
  include ActiveJob::TestHelper

  it "keeps feedback collection outside the dispatcher pool" do
    expect { HumanFeedbackCollectionJob.perform_later(123) }
      .to have_enqueued_job(HumanFeedbackCollectionJob).on_queue("within_1_hour")
  end

  context "with the native GoodJob adapter" do
    before do
      [ described_class, HumanFeedbackCollectionJob ].each do |klass|
        allow(klass).to receive(:queue_adapter)
          .and_return(GoodJob::Adapter.new(execution_mode: :external))
      end
    end

    it "orders dispatch ahead of an older persisted default-queue feedback job" do
      # Simulate feedback persisted before its queue was corrected.
      feedback = HumanFeedbackCollectionJob.set(queue: "default").perform_later(123)
      dispatcher = described_class.perform_later
      rows = GoodJob::Job.where(active_job_id: [ feedback.job_id, dispatcher.job_id ])
        .priority_ordered.schedule_ordered

      expect(rows.pluck(:active_job_id)).to eq([ dispatcher.job_id, feedback.job_id ])
      expect(rows.first.queue_name).to eq("within_30_seconds")
    end
  end
end
