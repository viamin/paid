# frozen_string_literal: true

require "rails_helper"

# @spec RAILS-CONTROL-PLANE-044
RSpec.describe "Persisted dispatcher incident adoption" do
  before do
    create(:account, id: 3) unless Account.exists?(3)
    [ ProcessRunQueueJob, HumanFeedbackCollectionJob ].each do |klass|
      allow(klass).to receive(:queue_adapter).and_return(GoodJob::Adapter.new(execution_mode: :external))
    end
    stub_const("ARGV", [ "apply" ])
    expect(GoodJob::Job.where(job_class: "ProcessRunQueueJob", performed_at: nil, finished_at: nil).count).to eq(0)
  end

  def persisted_dispatcher
    allow(ProcessRunQueueJob).to receive(:priority).and_return(0)
    HumanFeedbackCollectionJob.set(queue: "default", priority: 0).perform_later(123)
    active_job = ProcessRunQueueJob.perform_later
    allow(ProcessRunQueueJob).to receive(:priority).and_call_original
    GoodJob::Job.find_by!(active_job_id: active_job.job_id)
  end

  def apply_recorded_plan
    load Rails.root.join(".ephemeral-tests/reprioritize_dispatcher.rb")
  end

  it "repairs a dispatcher persisted before the class priority changed and preserves its execution identity" do
    dispatcher = persisted_dispatcher
    expect(ProcessRunQueueJob.priority).to eq(-10)
    expect(dispatcher.reload.priority).to eq(0)
    before = dispatcher.attributes.deep_dup
    payload = dispatcher.serialized_params.deep_dup
    feedback = GoodJob::Job.find_by!(job_class: "HumanFeedbackCollectionJob")
    feedback_before = feedback.attributes.deep_dup

    expect { apply_recorded_plan }.to output(/"state_preserved": true/).to_stdout

    expect(dispatcher.reload.priority).to eq(-10)
    expect(dispatcher.serialized_params.fetch("priority")).to eq(-10)
    expect(dispatcher.attributes.except("priority", "serialized_params", "updated_at"))
      .to eq(before.except("priority", "serialized_params", "updated_at"))
    expect(dispatcher.serialized_params.except("priority")).to eq(payload.except("priority"))
    expect(feedback.reload.attributes).to eq(feedback_before)
    expect(GoodJob::Job.where(id: [ dispatcher.id, feedback.id ]).priority_ordered.first.id).to eq(dispatcher.id)
  end

  it "leaves an already performed dispatcher untouched" do
    dispatcher = persisted_dispatcher
    dispatcher.update!(performed_at: Time.current)
    before = dispatcher.reload.attributes.deep_dup

    expect { apply_recorded_plan }.to output(/"status": "no_queued_dispatcher"/).to_stdout

    expect(dispatcher.reload.attributes).to eq(before)
  end

  it "leaves a dispatcher with a changed priority untouched" do
    dispatcher = persisted_dispatcher
    dispatcher.update!(priority: -5)
    before = dispatcher.reload.attributes.deep_dup

    expect { apply_recorded_plan }.to output(/"status": "state_changed"/).to_stdout

    expect(dispatcher.reload.attributes).to eq(before)
  end
end
