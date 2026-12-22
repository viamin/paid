# frozen_string_literal: true

require "rails_helper"

RSpec.describe BuildReviewDependencyImageJob do
  let(:reservation) { create(:execution_reservation) }
  let(:image_build) { reservation.review_dependency_build }
  let(:job) { described_class.new(image_build.id, reservation.id, reservation.generation) }

  before do
    allow(ReviewDependencyImages::Build).to receive(:call)
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
  it "rejects delivery before the scheduler has admitted the request" do
    job.perform(*job.arguments)

    expect(ReviewDependencyImages::Build).not_to have_received(:call)
    expect(reservation.reload.state).to eq("requested")
    expect(image_build.reload.started_at).to be_nil
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
  it "rejects a reservation belonging to another image" do
    other = create(:execution_reservation, account: reservation.account,
      project: reservation.project, user: reservation.user,
      review_dependency_build: create(:review_dependency_build, project: reservation.project,
        user: reservation.user))

    job.perform(image_build.id, other.id, other.generation)

    expect(ReviewDependencyImages::Build).not_to have_received(:call)
    expect(reservation.reload.state).to eq("requested")
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
  it "does not let the legacy delivery path bypass a scheduler-owned request" do
    described_class.new(image_build.id).perform(image_build.id)

    expect(ReviewDependencyImages::Build).not_to have_received(:call)
    expect(reservation.reload.state).to eq("requested")
  end

  context "with an admitted image" do
    before do
      reservation.update!(state: "waiting")
      reservation.update!(state: "admitted", admitted_at: Time.current, dispatch_job_id: job.job_id)
      image_build.update!(status: "queued")
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
    it "rejects a different delivery identity" do
      described_class.new(image_build.id, reservation.id, reservation.generation).perform(*job.arguments)

      expect(ReviewDependencyImages::Build).not_to have_received(:call)
      expect(reservation.reload.state).to eq("admitted")
      expect(reservation.started_at).to be_nil
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
    it "rejects an obsolete generation" do
      job.perform(image_build.id, reservation.id, reservation.generation + 1)

      expect(ReviewDependencyImages::Build).not_to have_received(:call)
      expect(reservation.reload.state).to eq("admitted")
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
    it "rejects delivery after the original queue deadline" do
      travel_to(reservation.request_expires_at + 1.second) do
        job.perform(*job.arguments)
      end

      expect(ReviewDependencyImages::Build).not_to have_received(:call)
      expect(reservation.reload.started_at).to be_nil
    end
  end
end
