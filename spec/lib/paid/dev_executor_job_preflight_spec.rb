# frozen_string_literal: true

require "rails_helper"
require "open3"
require "json"

RSpec.describe "Executor GoodJob ownership preflight" do # rubocop:disable RSpec/DescribeClass
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  self.use_transactional_tests = false

  let(:probe_jobs) { [] }
  let(:probe_processes) { [] }
  let(:preflight_code) do
    output, status = Open3.capture2e(
      { "PYTHONPATH" => Rails.root.join("bin/lib").to_s },
      "python3", "-c", "from dev_executor_handoff import PREFLIGHT; print(PREFLIGHT)"
    )
    raise "Native preflight extraction failed: #{output}" unless status.success?
    output
  end
  let(:test_context) do
    <<~RUBY
      require "rspec/mocks/standalone"
      allow(Rails.env).to receive(:development?).and_return(true)
      configurations = ActiveRecord::Base.configurations
      primary = configurations.configs_for(env_name: Rails.env, name: "primary")
      allow(configurations).to receive(:configs_for).and_call_original
      allow(configurations).to receive(:configs_for).with(env_name: Rails.env, name: "cable").and_return(primary)
    RUBY
  end

  after do
    probe_jobs.each(&:destroy!)
    probe_processes.each(&:destroy!)
  end

  it "preserves unclaimed interrupted history without counting it as executing" do
    job = build_job
    original = job.attributes

    expect(executing_jobs).to eq(0)
    expect(job.reload.attributes).to eq(original)
  end

  it "does not count a claim owned only by a natively inactive process" do
    owner = build_owner(active: false)
    build_job(owner: owner.id)

    expect(executing_jobs).to eq(0)
  end

  it "counts a current process claim" do
    owner = build_owner(active: true)
    build_job(owner: owner.id)

    expect(executing_jobs).to eq(1)
  end

  it "keeps unknown claim owners blocking" do
    build_job(owner: SecureRandom.uuid)

    expect(executing_jobs).to eq(1)
  end

  it "counts a live advisory claim even when its process record is inactive" do
    owner = build_owner(active: false)
    job = build_job(owner: owner.id)
    acquired = false

    job.advisory_lock do
      acquired = true
      expect(executing_jobs).to eq(1)
    end
    expect(acquired).to be(true)
  end

  it "counts a claimed job before it records its perform timestamp" do
    owner = build_owner(active: true)
    build_job(owner: owner.id, performed: false)

    expect(executing_jobs).to eq(1)
  end

  it "leaves unclaimed queued work available for ordinary recovery" do
    build_job(performed: false)

    expect(executing_jobs).to eq(0)
  end

  def build_job(owner: nil, performed: true)
    job = GoodJob::Job.build_for_enqueue(ProcessRunQueueJob.new)
    job.assign_attributes(performed_at: performed ? 1.minute.ago : nil, locked_by_id: owner)
    job.save!
    probe_jobs << job
    job
  end

  def build_owner(active:)
    owner = GoodJob::Process.create!(state: {}, updated_at: active ? Time.current : 6.minutes.ago)
    probe_processes << owner
    owner
  end

  def executing_jobs
    output, status = Open3.capture2e(
      { "RAILS_ENV" => "test", "PAID_EXECUTOR_REPLAY_REQUIRED" => "false" },
      "bin/rails", "runner", test_context + preflight_code
    )
    expect(status.success?).to be(true), output.lines.last(30).join
    line = output.lines.find { |value| value.start_with?("executor_preflight:") }
    expect(line).not_to be_nil
    JSON.parse(line.delete_prefix("executor_preflight:")).fetch("executing_jobs")
  end
end
