# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

RSpec.describe TrustedMeasurements::DeploymentSignal do
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012 TRUSTED-MEASUREMENTS-008
  def with_snapshot
    Dir.mktmpdir do |directory|
      root = Pathname(directory)
      git = ->(*args) { system("git", "-C", directory, *args, out: File::NULL, err: File::NULL, exception: true) }
      git.call("init", "-b", "main")
      git.call("config", "user.email", "snapshot@example.test")
      git.call("config", "user.name", "Snapshot fixture")
      root.join(".gitignore").write("tmp/\n")
      root.join("app.rb").write("original\n")
      git.call("add", ".gitignore", "app.rb")
      git.call("commit", "-m", "test: initialize fixture")
      source = root.join("tmp/dev-worker-generations", "a" * 32, "source")
      source.parent.mkpath
      git.call("worktree", "add", "--detach", source.to_s)
      source.join("app.rb").write("effective\n")
      git.call("-C", source.to_s, "add", "app.rb")
      git.call("-C", source.to_s, "commit", "-m", "test: freeze effective source")
      root.join("app.rb").write("effective\n")
      primary = described_class.current(root:, environment: "development")
      worker = described_class.current(root: source, environment: "development")
      state = { phase: "active", local_snapshot: true, source: source.to_s, generation: "a" * 32,
                target: worker.split(":")[1], snapshot: { primary_deployment_revision: primary } }
      journal = root.join("tmp/dev-worker-generations/current.json")
      journal.write(state.to_json)
      journal.chmod(0o600)
      yield root, source, primary, worker, journal
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "resolves a clean admitted snapshot only for its unchanged primary source" do
    with_snapshot do |root, _source, primary, worker, _journal|
      expect(described_class.for_workers(root:, deployment_revision: primary, environment: "development")).to eq(worker)
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "keeps later primary edits unavailable" do
    with_snapshot do |root, _source, primary, _worker, _journal|
      root.join("app.rb").write("later\n")
      expect(described_class.for_workers(root:, deployment_revision: primary, environment: "development")).to be_nil
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "keeps a mutated frozen checkout unavailable" do
    with_snapshot do |root, source, primary, _worker, _journal|
      source.join("app.rb").write("mutated\n")
      expect(described_class.for_workers(root:, deployment_revision: primary, environment: "development")).to be_nil
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "rejects malformed or unprivileged journal metadata" do
    with_snapshot do |root, _source, primary, _worker, journal|
      journal.chmod(0o644)
      expect(described_class.for_workers(root:, deployment_revision: primary, environment: "development")).to be_nil
      journal.chmod(0o600)
      state = JSON.parse(journal.read).merge("local_snapshot" => "true")
      journal.write(state.to_json)
      expect(described_class.for_workers(root:, deployment_revision: primary, environment: "development")).to be_nil
      journal.write("{")
      expect(described_class.for_workers(root:, deployment_revision: primary, environment: "development")).to be_nil
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "preserves production identity without local filesystem inspection" do
    expect(File).not_to receive(:open)
    expect(described_class.for_workers(deployment_revision: "release-1", environment: "production")).to eq("release-1")
  end
end
