# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_worker_generations"

RSpec.describe Paid::DevWorkerGenerations do
  let(:root) { Dir.mktmpdir("generations") }
  let(:readiness) { File.join(root, "ready") }
  let(:manager) { described_class.new(root, readiness:, timeout: 1) }
  let(:error) { Paid::WorkerAdmission::AdmissionError }
  let(:state) do
    { "phase" => "active", "target" => target, "source" => File.join(directory, "source"),
      "new_readiness" => directory, "old_readiness" => readiness, "handoff" => File.join(directory, "handoff"),
      "pool" => File.join(root, "pool"), "generation" => "fixture", "local_snapshot" => true, "good_job_adoption" => { "target" => target, "status" => "adopted" } }
  end
  let(:adoption) { instance_double(Paid::DevWorkerAdoption, adopt: true) }
  let(:supervisor) { instance_double(Paid::DevWorkerSupervisor) }

  before do
    allow(ENV).to receive(:fetch).with("RAILS_ENV", "development").and_return("development")
    FileUtils.mkdir_p([ directory, readiness ], mode: 0o700)
    allow(Paid::DevLocalUpdates).to receive(:enabled?).and_return(false)
    allow(Paid::DevWorkerAdoption).to receive(:new).and_return(adoption)
    allow(Paid::DevWorkerSupervisor).to receive(:new).and_return(supervisor)
  end

  after { FileUtils.remove_entry(root) }

  def target = "a" * 40
  def directory = File.join(root, "tmp/dev-worker-generations")
  def journal = File.join(directory, "current.json")
  def save(value) = Paid::WorkerAdmission.write_json(journal, value)
  def recorded = JSON.parse(File.read(journal))

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "refuses executor ownership, malformed state and unknown phases without fallback" do
    File.symlink("missing", File.join(directory, "executor-transition.json"))
    expect { manager.run }.to raise_error(error, /executor transition/)
    File.unlink(File.join(directory, "executor-transition.json"))
    File.write(journal, "{", perm: 0o600)
    expect { manager.run }.to raise_error(JSON::ParserError)
    save("phase" => "retired_executor")
    expect { manager.run("recover") }.to raise_error(error, /unknown generation phase/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "delegates an unmanaged legacy cohort and refuses managed recovery without a journal" do
    expect(manager.run).to eq(3)
    expect(manager.run("drained")).to eq(3)
    %w[rollback recover startup finish-drained verify-stopped].each do |mode|
      expect { manager.run(mode) }.to raise_error(error, /no managed generation/)
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
  it "routes dirty checkouts to automatic snapshots only when enabled" do
    allow(Paid::DevLocalUpdates).to receive(:enabled?).and_return(true)
    allow(manager).to receive(:primary_git).with("rev-parse", "--abbrev-ref", "HEAD").and_return("main")
    allow(manager).to receive(:primary_clean?).and_return(false)
    expect(manager).to receive(:prepare_snapshot).with(nil, local_only: false, revision: nil).and_return(0)
    expect(manager.run).to eq(0)
    save(state)
    expect(manager).to receive(:prepare_snapshot).with(state, local_only: false, revision: nil).and_return(0)
    expect(manager.run).to eq(0)
    allow(Paid::DevLocalUpdates).to receive(:enabled?).and_return(false)
    expect { manager.run }.to raise_error(error, /clean primary checkout/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020 DEVELOPMENT-ENVIRONMENT-UPDATE-024
  it "routes explicit pins and preserves the target of a pending handoff" do
    save(state)
    expect(manager).to receive(:prepare_snapshot).with(state, local_only: true, revision: "b" * 40).and_return(0)
    expect(manager.run("snapshot", revision: "b" * 40)).to eq(0)
    expect { manager.run("auto", revision: target) }.to raise_error(error, /explicit/)
    save(state.merge("phase" => "handoff"))
    allow(manager).to receive(:handoff).and_return("draining")
    expect(manager.run("snapshot", revision: "b" * 40)).to eq(2)
    expect(recorded.fetch("target")).to eq(target)
    expect { manager.run("startup") }.to raise_error(error, /active generation/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "rejects new pins during bootstrap or maintenance and protects local snapshot ownership" do
    %w[bootstrap_draining stopped maintenance].each do |phase|
      save(state.merge("phase" => phase))
      expect { manager.run("snapshot", revision: target) }.to raise_error(error, /immutable/)
    end
    save(state.merge("phase" => "handoff"))
    expect { manager.run("drained") }.to raise_error(error, /pending handoff/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
  it "finishes pending GoodJob adoption before a new capture" do
    allow(manager).to receive(:snapshot).and_return("poll" => {}, "agent" => {})
    allow(manager).to receive(:check_source)
    allow(adoption).to receive(:adopt).and_return(false)
    expect(manager).not_to receive(:prepare_snapshot)
    %w[auto snapshot].each do |mode|
      save(state.merge("good_job_adoption" => { "status" => "legacy_worker" }))
      expect(manager.run(mode)).to eq(2)
    end
    expect { manager.run("snapshot", revision: "b" * 40) }.to raise_error(error, /existing GoodJob adoption/)
    save(state.merge("good_job_adoption" => { "status" => "adopted", "target" => "b" * 40 }))
    expect(manager.run("snapshot")).to eq(2)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "launches a bootstrap once and adopts GoodJob only after activation" do
    save(state.merge("phase" => "bootstrap_starting"))
    launcher = instance_double(Paid::DevWorkerLaunch)
    allow(Paid::DevWorkerLaunch).to receive(:new).and_return(launcher)
    expect(launcher).to receive(:start).once
    snapshotter = instance_double(Paid::DevWorkerGenerationSnapshot)
    allow(Paid::DevWorkerGenerationSnapshot).to receive(:new).and_return(snapshotter)
    allow(snapshotter).to receive(:recover).and_return(nil, state)
    expect(manager.run("recover")).to eq(2)
    expect(adoption).not_to have_received(:adopt)
    save(state.merge("phase" => "bootstrap_draining"))
    expect(manager.run("recover")).to eq(0)
    expect(adoption).to have_received(:adopt).with(state)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012 DEVELOPMENT-ENVIRONMENT-UPDATE-021
  it "keeps local workers active while GoodJob is pending without moving the primary checkout" do
    save(state.merge("phase" => "handoff"))
    allow(manager).to receive(:handoff).and_return("complete")
    allow(adoption).to receive(:adopt).and_return(false)
    expect(adoption).not_to receive(:update_primary)
    expect(manager.run("recover")).to eq(2)
    expect(recorded.fetch("phase")).to eq("active")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "records retirement before updating primary and preserves the adopted phase on failure" do
    save(state.merge("phase" => "handoff", "local_snapshot" => false))
    expect(manager).to receive(:handoff).and_return("complete").ordered
    expect(adoption).to receive(:adopt).and_return(true).ordered
    expect(adoption).to receive(:update_primary).and_raise(error, "restart failed").ordered
    expect { manager.run("recover") }.to raise_error(error, /restart failed/)
    expect(recorded.fetch("phase")).to eq("adopted")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "restores the prior source and fingerprint on explicit or recovered rollback" do
    previous = { "source" => "old/source", "generation" => "old", "signing_digest" => "c" * 64,
                 "snapshot" => { "primary_deployment_revision" => "old-primary" } }
    allow(manager).to receive(:handoff).and_return("rolled_back")
    expect(adoption).not_to receive(:update_primary)
    %w[rollback recover].each do |mode|
      save(state.merge("phase" => "handoff", "old_revision" => "b" * 40, "previous_source" => previous, "signing_digest" => "d" * 64))
      expect(manager.run(mode)).to eq(0)
      expect(recorded).to include(previous.merge("target" => "b" * 40, "phase" => "active", "new_readiness" => readiness))
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "refuses concurrent recovery while another controller owns the update lock" do
    Paid::WorkerAdmission.with_controller_lock(File.join(directory, "update.lock")) do
      expect { manager.run("recover") }.to raise_error(error, /another controller/)
    end
  end

  def git(*args)
    environment = ENV.keys.grep(/\AGIT_/).to_h { |name| [ name, nil ] }
    output, error, result = Open3.capture3(environment, "git", *args, chdir: root)
    raise error unless result.success?

    output.strip
  end

  def prepare_upstream
    git("init", "-b", "main")
    git("config", "user.name", "Worker fixture")
    git("config", "user.email", "fixture@example.test")
    File.write(File.join(root, ".gitignore"), "tmp/\n")
    git("add", ".gitignore")
    git("commit", "-m", "test: establish baseline")
    initial = git("rev-parse", "HEAD")
    git("clone", "--bare", root, "tmp/upstream")
    git("remote", "add", "origin", "tmp/upstream")
    snapshot_revision = git("commit-tree", "HEAD^{tree}", "-p", initial, "-m", "test: local snapshot")
    git("worktree", "add", "-b", "upstream", "tmp/editor", initial)
    FileUtils.mkdir_p(File.join(root, "tmp/editor/app/services"))
    File.write(File.join(root, "tmp/editor/app/services/example.rb"), "example\n")
    git("-C", "tmp/editor", "add", "app/services/example.rb")
    git("-C", "tmp/editor", "commit", "-m", "test: upstream change")
    upstream = git("rev-parse", "upstream")
    git("push", "origin", "upstream:main")
    [ initial, snapshot_revision, upstream ]
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
  it "fetches an upstream advance without moving the editing checkout before adoption" do
    initial, snapshot_revision, upstream = prepare_upstream
    save(state.merge("target" => snapshot_revision, "good_job_adoption" => { "status" => "adopted", "target" => snapshot_revision }))
    worker = { "revision" => snapshot_revision, "slot_pool" => { "directory" => state.fetch("pool") } }
    allow(manager).to receive_messages(snapshot: { "agent" => worker, "poll" => worker }, check_cohort: nil,
      verify_sources: nil, check_capacity: nil, supervisor_status: "running", resume: 2)
    allow(supervisor).to receive_messages(primary_socket: File.join(root, ".overmind.sock"), web_running?: true)
    allow(Paid::DevLocalUpdates).to receive(:enabled?).and_return(true)
    expect(manager.run).to eq(2)
    expect(recorded.fetch("target")).to eq(upstream)
    expect(git("rev-parse", "HEAD")).to eq(initial)
    expect(git("status", "--porcelain")).to be_empty
  end

  context "with an active generation tracking main" do
    let(:changes) { "app/models/project.rb" }
    let(:old_revision) { "b" * 40 }

    before do
      save(state.merge("local_snapshot" => false))
      worker = { "revision" => old_revision, "slot_pool" => { "directory" => state.fetch("pool") } }
      allow(manager).to receive_messages(snapshot: { "agent" => worker, "poll" => worker },
                                         check_cohort: nil, verify_sources: nil)
      allow(manager).to receive(:primary_git).and_return("")
      allow(manager).to receive(:primary_git).with("rev-parse", "--abbrev-ref", "HEAD").and_return("main")
      allow(manager).to receive(:primary_git).with("rev-parse", "FETCH_HEAD").and_return(target)
      allow(manager).to receive(:primary_git).with("rev-parse", "HEAD").and_return(target)
      allow(manager).to receive(:primary_git).with("diff", "--name-only", "-z", old_revision, target).and_return(changes)
    end

    context "when a local snapshot is serving a clean checkout" do
      before do
        save(snapshot_state)
        worker = { "revision" => old_revision, "workspace" => state.fetch("source"), "slot_pool" => { "directory" => state.fetch("pool") } }
        allow(manager).to receive(:snapshot).and_return("agent" => worker, "poll" => worker)
        allow(manager).to receive_messages(check_capacity: nil, supervisor_status: "running", resume: 2)
        allow(supervisor).to receive_messages(primary_socket: File.join(root, ".overmind.sock"), web_running?: true, jobs_running?: true)
        allow(adoption).to receive(:observe).and_return([ "adopted", {} ])
      end

      let(:snapshot_state) do
        state.merge("target" => old_revision, "good_job_adoption" => { "target" => old_revision, "status" => "adopted" })
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
      it "selects upstream main with or without the local watcher" do
        [ true, false ].each do |enabled|
          save(snapshot_state)
          allow(Paid::DevLocalUpdates).to receive(:enabled?).and_return(enabled)
          expect(manager.run).to eq(2)
          expect(recorded).to include("target" => target, "phase" => "starting")
          expect(recorded["previous_source"]).to include("local_snapshot" => true)
          expect(recorded["local_snapshot"]).to be_falsey
        end
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
      it "adopts the exact upstream commit even when the snapshot tree already matches" do
        allow(manager).to receive(:primary_git).with("diff", "--name-only", "-z", old_revision, target).and_return("")
        expect(manager.run).to eq(2)
        expect(recorded.fetch("target")).to eq(target)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
      it "restores the local snapshot receipt on rollback" do
        original = state.merge("snapshot" => { "revision" => old_revision }, "target" => old_revision,
          "good_job_adoption" => { "status" => "adopted", "target" => old_revision })
        save(original)
        expect(manager.run).to eq(2)
        save(recorded.merge("phase" => "handoff"))
        allow(manager).to receive(:handoff).with(anything, rollback: true).and_return("rolled_back")
        expect(manager.run("rollback")).to eq(0)
        expect(recorded).to include(original.slice("source", "generation", "local_snapshot", "target", "snapshot"))
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
      it "preserves the live snapshot when web cannot be restarted" do
        allow(supervisor).to receive(:web_running?).and_return(false)
        expect { manager.run }.to raise_error(error, /primary web/)
        expect(recorded).to eq(snapshot_state)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
      it "identifies incompatible changes before capacity checks or launch" do
        allow(manager).to receive(:primary_git).with("diff", "--name-only", "-z", old_revision, target)
          .and_return("Gemfile.lock\0config/database.yml\0")
        expect(manager).not_to receive(:check_capacity)
        expect { manager.run }.to raise_error(error, /Gemfile.lock.*config\/database.yml/)
        expect(recorded).to eq(snapshot_state)
      end

      context "with an incoming column comment migration" do
        def path = "db/migrate/20270102000000_document_receipt.rb"

        def migration
          <<~RUBY
            class DocumentReceipt < ActiveRecord::Migration[8.1]
              BEFORE = "old"
              AFTER = "new"
              def up
                change_column_comment :agent_runs, :receipt, AFTER
              end
              def down
                change_column_comment :agent_runs, :receipt, BEFORE
              end
            end
          RUBY
        end
        def schema
          <<~RUBY
            ActiveRecord::Schema[8.1].define(version: 2026_12_31_000000) do
              create_table "agent_runs" do |t|
                t.jsonb "receipt", null: false, comment: "old"
              end
            end
          RUBY
        end
        def updated_schema = schema.sub("old", "new")

        before do
          allow(manager).to receive(:primary_git).with("rev-parse", "HEAD").and_return(old_revision)
          allow(manager).to receive(:primary_git).with("diff", "--name-only", "-z", old_revision, target)
            .and_return("app/models/project.rb\0#{path}\0db/schema.rb")
          allow(manager).to receive(:primary_git).with("diff", "--name-status", "--no-renames", "-z", old_revision, target, "--", "db")
            .and_return("A\0#{path}\0M\0db/schema.rb\0")
          allow(manager).to receive(:primary_git).with("show", "#{target}:#{path}").and_return(migration)
          allow(manager).to receive(:primary_git).with("show", "#{old_revision}:db/schema.rb").and_return(schema)
          allow(manager).to receive(:primary_git).with("show", "#{target}:db/schema.rb").and_return(updated_schema)
        end

        # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
        it "pins a matching comment migration to the target without updating the primary checkout" do
          expect(manager).not_to receive(:primary_git).with("merge", any_args)
          expect(manager.run).to eq(2)
          expect(recorded).to include("phase" => "starting", "target" => target, "comment_migration" => "20270102000000")
        end

        # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
        it "routes an extra operation to exclusive maintenance even when the schema only changes a comment" do
          allow(manager).to receive(:primary_git).with("show", "#{target}:#{path}")
            .and_return(migration.sub("def up", "def up\n    remove_column :agent_runs, :status"))
          expect(manager).to receive(:resume_schema).with(hash_including("schema_update" => hash_including("target" => target))).and_return(2)
          expect(manager.run).to eq(2)
        end

        # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
        it "routes a concurrent structural change to the same column to exclusive maintenance" do
          allow(manager).to receive(:primary_git).with("show", "#{target}:db/schema.rb")
            .and_return(updated_schema.sub("null: false", "null: true"))
          expect(manager).to receive(:resume_schema).and_return(2)
          expect(manager.run).to eq(2)
        end

        # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
        it "keeps the old workers serving if GoodJob cannot be controlled" do
          allow(manager).to receive(:primary_git).with("show", "#{target}:db/schema.rb")
            .and_return(updated_schema.sub("null: false", "null: true"))
          allow(supervisor).to receive(:jobs_running?).and_return(false)
          expect(manager).not_to receive(:resume_schema)
          expect { manager.run }.to raise_error(error, /controllable web and GoodJob/)
          expect(recorded).to eq(snapshot_state)
        end

        # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
        it "keeps interpolated comments out of the rolling path and rejects edits to existing migrations" do
          allow(manager).to receive(:primary_git).with("show", "#{target}:#{path}")
            .and_return(migration.sub('"new"', '"#{call_me}"'))
          expect(manager).to receive(:resume_schema).once.and_return(2)
          expect(manager.run).to eq(2)
          allow(manager).to receive(:primary_git).with("show", "#{target}:#{path}").and_return(migration)
          allow(manager).to receive(:primary_git).with("diff", "--name-status", "--no-renames", "-z", old_revision, target, "--", "db")
            .and_return("M\0#{path}\0M\0db/schema.rb\0")
          expect { manager.run }.to raise_error(error, /coordinated maintenance/)
          expect(recorded).to eq(snapshot_state)
        end
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-007 DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "pins a new migration before draining the active snapshot and resumes it without fetching again" do
        path = "db/migrate/20270102000000_add_receipt.rb"
        allow(manager).to receive(:primary_git).with("rev-parse", "HEAD").and_return(old_revision)
        allow(manager).to receive(:primary_git).with("diff", "--name-only", "-z", old_revision, target)
          .and_return("#{path}\0db/schema.rb\0app/models/project.rb")
        allow(manager).to receive(:primary_git).with("diff", "--name-status", "--no-renames", "-z", old_revision, target, "--", "db")
          .and_return("A\0#{path}\0M\0db/schema.rb\0")
        allow(manager).to receive(:resume_schema) do |original|
          expect(original.dig("schema_update", "target")).to eq(target)
          save(original.merge("phase" => "maintenance"))
          2
        end
        expect(manager.run).to eq(2)
        expect(manager).not_to receive(:primary_git).with("fetch", any_args)
        expect(manager.run("recover")).to eq(2)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-007 DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "does not start replacement workers on migration failure and retries the pinned target" do
        plan = { "target" => target, "old_revision" => old_revision, "old_readiness" => directory, "phase" => "starting" }
        save(snapshot_state.merge("phase" => "stopped", "schema_update" => plan))
        maintenance = instance_double(Paid::DevWorkerMaintenance, drain: 4)
        allow(Paid::DevWorkerMaintenance).to receive(:new).and_return(maintenance)
        updater = described_class.new(root, readiness:, timeout: 1)
        allow(updater).to receive(:stop_control_plane)
        allow(updater).to receive(:command).and_raise(error, "migration failed")
        expect(updater).not_to receive(:launcher)
        expect { updater.run("recover") }.to raise_error(error, /migration failed/)
        expect(recorded).to include("phase" => "stopped", "schema_update" => plan)
      end

      def stopped_schema_updater
        plan = state.merge("old_revision" => old_revision, "old_readiness" => directory, "phase" => "starting")
        original = snapshot_state.merge("phase" => "stopped", "schema_update" => plan)
        maintenance = instance_double(Paid::DevWorkerMaintenance, drain: 4, verify_stopped: nil)
        allow(Paid::DevWorkerMaintenance).to receive(:new).and_return(maintenance)
        launcher = instance_double(Paid::DevWorkerLaunch)
        allow(Paid::DevWorkerLaunch).to receive(:new).and_return(launcher)
        handoff = instance_double(Paid::WorkerAdmission::RollingWorkerHandoff, verify_standby: nil)
        allow(Paid::WorkerAdmission::RollingWorkerHandoff).to receive(:new).and_return(handoff)
        allow(supervisor).to receive(:jobs_running?).and_return(false, true)
        workers = { "poll" => { "service_identity" => "fixture" }, "agent" => { "service_identity" => "fixture" } }
        save(original.merge("maintenance_snapshots" => workers))
        updater = described_class.new(root, readiness:, timeout: 1)
        allow(updater).to receive_messages(snapshot: workers, verify_startup_web: nil, stop_control_plane: nil,
                                           primary_git: "", supervisor_status: "running", command: "")
        allow(updater).to receive(:primary_git).with("rev-parse", "--abbrev-ref", "HEAD").and_return("main")
        allow(updater).to receive(:primary_git).with("rev-parse", "HEAD").and_return(target)
        [ updater, workers, launcher, handoff ]
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-007 DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "resumes the same standby after migration and releases it only after both services adopt" do
        updater, workers, launcher, handoff = stopped_schema_updater
        expect(updater).to receive(:command).with("env", "PAID_SKIP_AUTO_SCHEMA_DUMP=1", "bin/rails", "db:migrate", timeout: 120).once
        expect(launcher).to receive(:start).once.and_return(workers)
        expect(adoption).to receive(:adopt).twice.and_return(false, true)
        expect(adoption).to receive(:update_primary).ordered
        expect(handoff).to receive(:release_standby).once.ordered
        expect(updater.run("recover")).to eq(2)
        expect(recorded.fetch("phase")).to eq("adopted")
        expect(updater.run("recover")).to eq(0)
        expect(recorded.fetch("phase")).to eq("active")
        expect(recorded).not_to have_key("schema_stop")
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024 DEVELOPMENT-ENVIRONMENT-UPDATE-025
      it "automatically drains prepared dependency changes without fetching from the watcher" do
        allow(manager).to receive(:primary_git).with("diff", "--name-only", "-z", old_revision, target).and_return("Gemfile.lock")
        allow(manager).to receive(:primary_git).with("for-each-ref", "--format=%(objectname)", "refs/remotes/origin/main").and_return(target)
        allow(manager).to receive_messages(command: "", resume_snapshot: 2)
        expect(manager.run).to eq(2)
        expect(recorded).to include("coordinated_maintenance" => true)
        save(snapshot_state)
        allow(Paid::DevLocalUpdates).to receive(:enabled?).and_return(true)
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("DEV_UPDATE_TRIGGER_SOURCE").and_return("local_source_watcher")
        expect(manager).not_to receive(:primary_git).with("fetch", anything, anything)
        expect(manager.run("snapshot")).to eq(2)
        expect(recorded).to include("coordinated_maintenance" => true)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "does not drain a cohort that differs from the active journal" do
        save(snapshot_state.merge("source" => File.join(root, "different")))
        expect(manager).not_to receive(:check_capacity)
        expect { manager.run("drained") }.to raise_error(error, /active snapshot/)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "prepares an exclusive standby for integrated dependencies on explicit maintenance" do
        allow(manager).to receive(:primary_git).with("diff", "--name-only", "-z", old_revision, target)
          .and_return("Gemfile.lock\0yarn.lock\0.dockerignore\0formal/review-verification/OOM.md\0bin/lib/dev_local_updates.rb")
        allow(manager).to receive_messages(command: "", resume_snapshot: 2)
        expect(manager.run("drained")).to eq(2)
        expect(recorded).to include("phase" => "bootstrap_starting", "target" => target, "coordinated_maintenance" => true)
        expect(recorded.fetch("bootstrap_originals").keys).to match_array(%w[agent poll])
        expect(manager).not_to have_received(:resume)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "defers unintegrated or unsafe maintenance before creating a standby" do
        allow(manager).to receive(:primary_git).with("rev-parse", "HEAD").and_return(old_revision)
        expect { manager.run("drained") }.to raise_error(error, /integrate upstream/)
        allow(manager).to receive(:primary_git).with("rev-parse", "HEAD").and_return(target)
        allow(manager).to receive(:primary_git).with("diff", "--name-only", "-z", old_revision, target)
          .and_return("Gemfile.lock\0app/temporal/workflows/new.rb")
        expect { manager.run("drained") }.to raise_error(error, /app\/temporal\/workflows/)
        expect(recorded).to eq(snapshot_state)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "keeps the active snapshot when the installed dependencies fail preflight" do
        allow(manager).to receive(:command).and_raise(error, "invalid dependencies")
        expect { manager.run("drained") }.to raise_error(error, /invalid dependencies/)
        expect(recorded).to eq(snapshot_state)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "checks the primary supervisor before recording any maintenance intent" do
        allow(manager).to receive_messages(command: "", supervisor_status: nil)
        expect { manager.run("drained") }.to raise_error(error, /primary web supervisor/)
        expect(recorded).to eq(snapshot_state)
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "finishes GoodJob and primary adoption after a coordinated drain" do
        save(state.merge("phase" => "bootstrap_activating", "local_snapshot" => false, "coordinated_maintenance" => true))
        snapshotter = instance_double(Paid::DevWorkerGenerationSnapshot)
        allow(Paid::DevWorkerGenerationSnapshot).to receive(:new).and_return(snapshotter)
        allow(snapshotter).to receive(:recover).and_return(recorded.merge("phase" => "adopted"))
        expect(adoption).to receive(:adopt).ordered.and_return(true)
        expect(adoption).to receive(:update_primary).ordered
        expect(described_class.new(root, readiness:, timeout: 1).run("recover")).to eq(0)
        expect(recorded.fetch("phase")).to eq("active")
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    it "records the replacement identity before launching and resumes the same handoff" do
      allow(manager).to receive(:check_capacity)
      launcher = instance_double(Paid::DevWorkerLaunch)
      allow(Paid::DevWorkerLaunch).to receive(:new).and_return(launcher)
      expect(launcher).to receive(:start).once do
        expect(recorded).to include("phase" => "starting", "generation" => File.basename(recorded.fetch("new_readiness")))
      end
      allow(manager).to receive(:handoff).and_return("draining")
      expect(manager.run).to eq(2)
      expect(recorded.fetch("phase")).to eq("handoff")
      expect(manager).not_to receive(:primary_git)
      expect(manager.run("recover")).to eq(2)
      allow(manager).to receive(:handoff).with(anything, rollback: true).and_return("rolled_back")
      expect(manager.run("rollback")).to eq(0)
      expect(recorded).to include("source" => state.fetch("source"), "generation" => state.fetch("generation"),
                                  "target" => old_revision, "new_readiness" => directory)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    it "preserves the active generation when capacity is insufficient" do
      allow(manager).to receive(:check_capacity).and_raise(error, "insufficient capacity")
      expect(manager).not_to receive(:launcher)
      expect { manager.run }.to raise_error(error, /capacity/)
      expect(recorded.fetch("phase")).to eq("active")
    end

    context "with incompatible changes since worker boot" do
      let(:changes) { "db/migrate/new.rb" }

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "requires drained maintenance even if the primary already has the target" do
        expect(manager).not_to receive(:launcher)
        expect { manager.run }.to raise_error(error, /--drained/)
        expect(recorded.fetch("phase")).to eq("active")
      end
    end

    context "without changes" do
      let(:changes) { "" }

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
      it "synchronizes prompt defaults without starting a replacement" do
        expect(manager).to receive(:command).with("bin/rails", "prompts:sync_defaults", timeout: 60)
        expect(manager).not_to receive(:launcher)
        expect(manager.run).to eq(0)
      end
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "retries transient web failures within the startup budget" do
    allow(manager).to receive(:supervisor_status).and_return("running")
    allow(manager).to receive(:sleep)
    allow(manager).to receive(:monotonic).and_return(0, 0.5, 1)
    allow(supervisor).to receive(:verify_web_service).and_raise(Errno::ECONNREFUSED)
    expect { manager.send(:verify_startup_web, "socket") }.to raise_error(Errno::ECONNREFUSED)
    expect(supervisor).to have_received(:verify_web_service).twice
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "only allows known paths for rolling adoption" do
    paths = %w[app/services/foo.rb app/temporal/activities/foo.rb docs/guide.md bin/dev-update
               bin/lib/dev_worker_generations.rb bin/lib/dev_worker_snapshot.rb bin/lib/dev_worker_generation_snapshot.rb]
    expect(Paid::DevWorkerGenerationSnapshot.compatible?(paths)).to be(true)
    %w[app/temporal/workflows/agent.rb config/database.yml db/migrate/new.rb Gemfile.lock bin/temporal_worker
       bin/dev-temporal-worker lib/paid/worker_admission.rb bin/lib/dev_worker_generations.py
       bin/lib/dev_local_updates.py unknown Procfile.dev].each do |path|
      expect(Paid::DevWorkerGenerationSnapshot.compatible?([ path ])).to be(false)
    end
    expect(Paid::DevWorkerGenerationSnapshot.compatible?([ "app/services/new\nconfig/database.yml" ])).to be(false)
  end

  context "with recorded startup readiness" do
    let(:workers) do
      %w[poll agent].to_h do |role|
        [ role, { "pid" => 100, "workspace" => state.fetch("source"), "revision" => target,
                  "boot_id" => SecureRandom.uuid, "service_identity" => "b" * 64 } ]
      end
    end
    let(:launcher) { instance_double(Paid::DevWorkerLaunch) }
    let(:controller) { instance_double(Paid::WorkerAdmission::RollingWorkerHandoff) }

    before do
      save(state)
      Paid::WorkerAdmission::RollingWorkerHandoff.readiness_paths(directory).each do |role, path|
        Paid::WorkerAdmission.write_json(path, "admission" => workers.fetch(role))
      end
      allow(manager).to receive(:check_source)
      allow(Paid::DevWorkerLaunch).to receive(:new).and_return(launcher)
      allow(Paid::WorkerAdmission::RollingWorkerHandoff).to receive(:new).and_return(controller)
      allow(supervisor).to receive(:verify_status)
      allow(manager).to receive(:verify_startup_web)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    it "reuses both live supervisors and checks web health even on a repeated startup" do
      allow(manager).to receive(:supervisor_status).and_return("running")
      expect(launcher).to receive(:verify_workers).with(workers).and_return(workers)
      expect(launcher).not_to receive(:cold_launch)
      expect(manager.run("startup")).to eq(0)
      expect(manager).to have_received(:verify_startup_web)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    it "refuses partial supervision without launching another worker" do
      allow(manager).to receive(:supervisor_status).and_return("running", nil)
      expect(launcher).not_to receive(:cold_launch)
      expect { manager.run("startup") }.to raise_error(error, /partial startup/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    it "checks cold startup ownership before launch and releases only verified standby workers" do
      allow(manager).to receive(:supervisor_status).and_return(nil, nil, "running")
      expect(supervisor).to receive(:verify_cold_start).ordered
      expect(launcher).to receive(:cold_launch).with(workers).and_return(workers).ordered
      expect(controller).to receive(:verify_standby).with(workers).ordered
      expect(controller).to receive(:release_standby).ordered
      expect(adoption).to receive(:adopt).and_return(true).ordered
      expect(manager.run("startup")).to eq(0)
      expect(manager).to have_received(:verify_startup_web)
    end
  end
end
