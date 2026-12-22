# frozen_string_literal: true

require "rails_helper"

# @spec RAILS-CONTROL-PLANE-047
RSpec.describe WorkerSettings::MigrateJobQueues do
  def enqueue(klass, queue: "default")
    klass.set(queue: queue, wait_until: 1.hour.from_now).perform_later(123)
  end

  around do |example|
    previous = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    example.run
  ensure
    ActiveJob::Base.queue_adapter = previous
  end

  it "moves due and future jobs by class while preserving identity, arguments, attempts and schedule" do
    queued = enqueue(HumanFeedbackCollectionJob)
    job = GoodJob::Job.find_by!(active_job_id: queued.job_id)
    before = job.attributes

    expect(described_class.call.fetch(:migrated)).to eq(1)
    job.reload
    expect(job.queue_name).to eq("within_1_hour")
    expect(job.serialized_params.fetch("queue_name")).to eq("within_1_hour")
    expect(job.attributes.except("queue_name", "serialized_params"))
      .to eq(before.except("queue_name", "serialized_params"))
    expect(job.serialized_params.except("queue_name")).to eq(before.fetch("serialized_params").except("queue_name"))
    expect(described_class.call.fetch(:migrated)).to eq(0)
  end

  it "does not rewrite performed, completed or claimed deliveries" do
    performed = GoodJob::Job.find_by!(active_job_id: enqueue(HumanFeedbackCollectionJob).job_id)
    finished = GoodJob::Job.find_by!(active_job_id: enqueue(HumanFeedbackCollectionJob).job_id)
    claimed = GoodJob::Job.find_by!(active_job_id: enqueue(HumanFeedbackCollectionJob).job_id)
    performed.update_columns(performed_at: Time.current)
    finished.update_columns(finished_at: Time.current)
    claimed.update_columns(locked_at: Time.current)

    expect(described_class.call.fetch(:migrated)).to eq(0)
    expect([ performed, finished, claimed ].map { |row| row.reload.queue_name }).to all(eq("default"))
  end

  it "leaves unknown classes and explicit custom queues intact" do
    unknown = GoodJob::Job.find_by!(active_job_id: enqueue(HumanFeedbackCollectionJob).job_id)
    unknown.update_columns(job_class: "RemovedJob", serialized_params: unknown.serialized_params.merge("job_class" => "RemovedJob"))
    custom = GoodJob::Job.find_by!(active_job_id: enqueue(HumanFeedbackCollectionJob, queue: "operator_queue").job_id)

    expect(described_class.call.fetch(:migrated)).to eq(0)
    expect(unknown.reload.queue_name).to eq("default")
    expect(custom.reload.queue_name).to eq("operator_queue")
  end

  it "takes GoodJob's native execution lock before changing a delivery" do
    job = GoodJob::Job.find_by!(active_job_id: enqueue(HumanFeedbackCollectionJob).job_id)
    config = GoodJob::Job.connection_db_config.configuration_hash
    holder = PG.connect(host: config[:host], port: config[:port], user: config[:username],
      password: config[:password], dbname: config[:database])
    expression = GoodJob::Job.advisory_lock_bigint_sql("$1::text")
    holder.exec_params("SELECT pg_advisory_lock(#{expression})", [ job.lockable_key ])

    expect(described_class.call.fetch(:migrated)).to eq(0)
    expect(job.reload.queue_name).to eq("default")
  ensure
    holder&.close
  end
end
