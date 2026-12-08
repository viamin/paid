# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::RecoverCheckout do # @spec CONTAINER-RUNTIME-068 CONTAINER-RUNTIME-081
  let(:project) { create(:project) }
  let(:selection) { { "selection_mode" => "automatic", "agent_image_id" => 123 } }
  let(:run) do
    create(:agent_run, project: project, goal: "review", trigger_type: "automatic", status: "running",
      source_pull_request_number: 42, container_id: "rejected", container_host: "local", worktree_path: "/workspace",
      branch_name: "review-42", expected_remote_head_sha: "c" * 40, authority_grants: { "grants" => [ { "kind" => "test" } ] },
      external_metadata: {
        ReviewDependencyImages::Selection::KEY => selection,
        ReviewDependencyImages::AutomaticSelection::KEY => { "version" => 1, "status" => "selected", "agent_image_id" => 123 },
        "review_dependency_capability" => { "status" => "unavailable" }
      })
  end
  let(:old_service) { instance_double(Containers::Provision, cleanup: true) }
  let(:new_service) { instance_double(Containers::Provision) }

  before do
    FeatureFlags.disable!(:execution_runner_enabled, project: project)
    allow(Containers::Provision).to receive(:reconnect).with(agent_run: run, container_id: "rejected", worktree_path: "/workspace").and_return(old_service)
    allow(Containers::PoolManager).to receive(:new).with(project: project).and_return(instance_double(Containers::PoolManager, acquire: nil))
    allow(Containers::Provision).to receive(:new).and_return(new_service)
    allow(new_service).to receive(:provision).and_return(Containers::Provision::Result.success(container_id: "ordinary", container_host: "local"))
  end

  def recover
    described_class.call(run: run, rejected_selection: selection, rejected_container_id: "rejected")
  end

  it "replaces the rejected sandbox once in the same run without changing review authority" do
    run
    expect { expect(recover).to be(true) }.not_to change(AgentRun, :count)

    expect(run.reload).to have_attributes(container_id: "ordinary", expected_remote_head_sha: "c" * 40, started_at: nil)
    expect(run.authority_grants).to eq("grants" => [ { "kind" => "test" } ])
    expect(run.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(run.external_metadata.fetch(ReviewDependencyImages::AutomaticSelection::KEY)).to include(
      "status" => "fallback", "reason" => "checkout_verification_failed")
    expect(old_service).to have_received(:cleanup).with(force: true).once
    expect(Containers::Provision).to have_received(:new).with(hash_including(worktree_path: "/workspace"))
    expect(Containers::Provision).not_to have_received(:new).with(hash_including(:image))
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  it "reuses a completed replacement on activity retries and delayed failure delivery" do
    recover
    expect(described_class.call(run: run)).to be(true)
    expect(recover).to be(true)
    expect(new_service).to have_received(:provision).once
  end

  it "keeps the rejected container owned and never allocates when cleanup fails" do
    allow(old_service).to receive(:cleanup).and_return(false)

    expect { recover }.to raise_error(Containers::Provision::ProvisionError)

    expect(run.reload.container_id).to eq("rejected")
    expect(new_service).not_to have_received(:provision)
    expect(run.external_metadata.dig(ReviewDependencyImages::AutomaticSelection::KEY, "status")).to eq("fallback")
  end

  it "recognizes a replacement persisted before an interrupted completion receipt" do
    allow(new_service).to receive(:provision) do
      run.update!(container_id: "ordinary", container_host: "local")
      raise Containers::Provision::ProvisionError, "interrupted after persistence"
    end
    expect { recover }.to raise_error(Containers::Provision::ProvisionError)

    expect(described_class.call(run: run.reload)).to be(true)
    expect(new_service).to have_received(:provision).once
    expect(old_service).to have_received(:cleanup).once
    expect(run.reload.container_id).to eq("ordinary")
  end

  it "preserves an explicit selection installed before recovery" do
    run.update!(external_metadata: run.external_metadata.merge(ReviewDependencyImages::Selection::KEY => selection.except("selection_mode")))

    expect(recover).to be(false)
    expect(run.reload.container_id).to eq("rejected")
    expect(old_service).not_to have_received(:cleanup)
  end

  it "does not replace a container after provider execution has started" do
    run.update!(started_at: Time.current)

    expect(recover).to be(false)
    expect(old_service).not_to have_received(:cleanup)
  end

  it "does not recover a stale failure from a different container" do
    run.update!(container_id: "other-container")

    expect(recover).to be(false)
    expect(old_service).not_to have_received(:cleanup)
  end

  it "does not allocate for ordinary reviews without a pending recovery" do
    run.update!(external_metadata: {})

    expect(described_class.call(run: run)).to be(false)
    expect(new_service).not_to have_received(:provision)
  end

  it "rejects an overlapping recovery and permits progress after its lock is released" do
    run
    key = "paid:prepared-review-checkout-fallback:#{run.id}"
    other = PG.connect(AgentRun.connection.raw_connection.conninfo_hash.compact_blank)
    begin
      AgentRun.cache do
        query = AgentRun.sanitize_sql_array([ "SELECT pg_try_advisory_lock(hashtextextended(?, 0))", key ])
        expect(AgentRun.connection.select_value(query)).to be(true)
        AgentRun.connection.execute(AgentRun.sanitize_sql_array([ "SELECT pg_advisory_unlock(hashtextextended(?, 0))", key ]))
        expect(other.exec_params("SELECT pg_try_advisory_lock(hashtextextended($1, 0))", [ key ]).getvalue(0, 0)).to eq("t")
        expect { recover }.to raise_error(Containers::Provision::ProvisionError, /already active/)
        expect(old_service).not_to have_received(:cleanup)
      end
    ensure
      other.close
    end

    expect(recover).to be(true)
    expect(new_service).to have_received(:provision).once
  end

  it "does not renew the reviewed head after a failed ordinary provision" do
    allow(new_service).to receive(:provision).and_raise(Containers::Provision::ProvisionError, "provision failed")
    expect { recover }.to raise_error(Containers::Provision::ProvisionError)
    run.update!(expected_remote_head_sha: "e" * 40)

    expect { described_class.call(run: run) }.to raise_error(ReviewDependencyImages::Selection::UnavailableError, /authority changed/)
    expect(new_service).to have_received(:provision).once
  end

  it "does not silently adopt a different container after replacement completed" do
    recover
    run.update!(container_id: "unknown-replacement")

    expect { described_class.call(run: run) }.to raise_error(ReviewDependencyImages::Selection::UnavailableError, /identity changed/)
    expect(new_service).to have_received(:provision).once
    expect(old_service).to have_received(:cleanup).once
  end

  it "propagates cancellation and releases the recovery lock" do
    allow(new_service).to receive(:provision).and_raise(Temporalio::Error::CanceledError, "review canceled")

    expect { recover }.to raise_error(Temporalio::Error::CanceledError)

    other = PG.connect(AgentRun.connection.raw_connection.conninfo_hash.compact_blank)
    begin
      key = "paid:prepared-review-checkout-fallback:#{run.id}"
      expect(other.exec_params("SELECT pg_try_advisory_lock(hashtextextended($1, 0))", [ key ]).getvalue(0, 0)).to eq("t")
    ensure
      other.close
    end
    expect(run.reload.external_metadata.dig(ReviewDependencyImages::AutomaticSelection::KEY, "status")).to eq("fallback")
  end
end
