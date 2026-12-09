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

  def fail_runtime_reset_after_cleanup
    cleanup_confirmed = false
    allow(old_service).to receive(:cleanup) { cleanup_confirmed = true }
    fail_metadata_write = true
    allow(AgentRun.connection).to receive(:exec_update).and_wrap_original do |query, sql, *args, **kwargs|
      if fail_metadata_write && cleanup_confirmed && sql.include?('UPDATE "agent_runs"') && sql.include?('"external_metadata"')
        fail_metadata_write = false
        raise ActiveRecord::StatementInvalid, "simulated metadata write failure"
      end
      query.call(sql, *args, **kwargs)
    end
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

  it "resolves an ordinary image instead of reusing the rejected runtime selection" do # @spec IMMUTABLE-IMAGE-002
    reference = "ghcr.io/example/prepared@sha256:#{'a' * 64}"
    run.record_runtime_image_selection!("requested_image" => reference, "resolved_image" => reference, "immutable" => false)
    resolved_images = []
    allow(Containers::Provision).to receive(:new).and_wrap_original do |constructor, **options|
      provisioner = constructor.call(**options)
      resolved_images << provisioner.options[:image]
      allow(provisioner).to receive(:provision).and_return(Containers::Provision::Result.success(container_id: "ordinary", container_host: "local"))
      provisioner
    end

    recover

    expect(resolved_images).to eq([ Containers::ImageResolver::BASE_IMAGE ])
    expect(run.reload.runtime_image_selection).to include("resolved_image" => Containers::ImageResolver::BASE_IMAGE)
  end

  it "keeps the rejected container owned and never allocates when cleanup fails" do
    selection = { "resolved_image" => "prepared:image" }
    run.record_runtime_image_selection!(selection)
    allow(old_service).to receive(:cleanup).and_return(false)

    expect { recover }.to raise_error(Containers::Provision::ProvisionError)

    expect(run.reload.container_id).to eq("rejected")
    expect(run.runtime_image_selection).to eq(selection)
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

  it "keeps ownership and image provenance together when clearing the old runtime fails" do # @spec IMMUTABLE-IMAGE-002
    runtime = { "resolved_image" => "prepared:image" }
    run.record_runtime_image_selection!(runtime)
    fail_runtime_reset_after_cleanup

    expect { recover }.to raise_error(Containers::Provision::ProvisionError)
    expect(run.reload.container_id).to eq("rejected")
    expect(run.runtime_image_selection).to eq(runtime)
    expect(new_service).not_to have_received(:provision)

    allow(Containers::Provision).to receive(:reconnect).with(agent_run: run, container_id: "rejected", worktree_path: "/workspace")
      .and_raise(Containers::Provision::ProvisionError, "Container rejected not found")
    expect(described_class.call(run: run)).to be(true)
    expect(run.reload.runtime_image_selection).to be_nil
    expect(new_service).to have_received(:provision).once
    expect(old_service).to have_received(:cleanup).once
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
      # Closing the client socket does not wait for server-side lock release.
      expect(other.exec_params("SELECT pg_advisory_unlock(hashtextextended($1, 0))", [ key ]).getvalue(0, 0)).to eq("t")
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
