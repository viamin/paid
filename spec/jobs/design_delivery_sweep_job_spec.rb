# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe DesignDeliverySweepJob do
  include_context "with design delivery"

  # @spec AUTO-MERGE-023
  it "redelivers unfinished merged work and excludes revoked work" do
    authorization.update!(merged_sha: merged_sha)
    expect { described_class.perform_now }.to have_enqueued_job(DesignDeliveryJob).with(project.id, authorization.id)
    authorization.update!(revoked_at: Time.current)
    expect { described_class.perform_now }.not_to have_enqueued_job(DesignDeliveryJob)
  end

  # @spec AUTO-MERGE-023
  it "does not infer delegation from an ordinary design PR" do
    pull_request
    expect { described_class.perform_now }.not_to have_enqueued_job(DesignDeliveryJob)
  end
end
