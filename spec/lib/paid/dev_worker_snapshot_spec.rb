# frozen_string_literal: true

require "tmpdir"
require "open3"
require "fileutils"
require "shellwords"
require_relative "../../../bin/lib/dev_worker_snapshot"

RSpec.describe Paid::DevWorkerSnapshot do # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-010
  let(:temporary) { Dir.mktmpdir("snapshot") }
  let(:root) { File.join(temporary, "repo") }
  let(:destination) { File.join(temporary, "generation/source") }
  let(:snapshot) { described_class.new(root) }
  let(:error) { described_class::Error }
  let(:code) { File.join(root, "app/code.rb") }
  let(:index) { File.binread(File.join(root, ".git/index")) }
  let(:head) { git("rev-parse", "HEAD") }
  let(:migration) { "db/migrate/20261208000000_add_example.rb" }

  before do
    FileUtils.mkdir_p(root)
    git("init", "-b", "main")
    git("config", "user.name", "Snapshot fixture")
    git("config", "user.email", "snapshot@example.test")
    git("config", "core.hooksPath", File.join(root, ".git/hooks"))
    write("app/code.rb", "original\n")
    write(".gitignore", ".env\ntmp/\n")
    git("add", "app/code.rb", ".gitignore")
    git("commit", "-m", "test: initialize fixture")
  end

  after { FileUtils.remove_entry(temporary) }

  def git(*args, cwd: root)
    environment = ENV.keys.grep(/\AGIT_/).to_h { |name| [ name, nil ] }
    output, errors, status = Open3.capture3(environment, "git", "-C", cwd, *args)
    raise errors unless status.success?

    output.strip
  end

  def write(name, content, mode: 0o644)
    path = File.join(root, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
    File.chmod(mode, path)
    path
  end

  def hook(name, body)
    write(".git/hooks/#{name}", "#!/bin/sh\n#{body}\n", mode: 0o755)
  end

  def expect_preserved
    expect(git("rev-parse", "HEAD")).to eq(head)
    expect(File.binread(File.join(root, ".git/index"))).to eq(index)
  end

  def expect_discarded
    expect(File).not_to exist(destination)
    expect(git("worktree", "list", "--porcelain")).not_to include(destination)
    expect(git("branch", "--list", "paid/local-snapshot/*")).to be_empty
  end

  it "preserves the primary HEAD, index, effective edits, modes and untracked source" do
    File.write(code, "staged\n")
    git("add", "app/code.rb")
    File.write(code, "effective\n")
    write("app/new.rb", "new\n", mode: 0o755)
    write(".env", "DO_NOT_COPY=fixture\n")
    head
    index
    result = snapshot.capture(destination)
    expect(File.read(File.join(destination, "app/code.rb"))).to eq("effective\n")
    expect(File.stat(File.join(destination, "app/new.rb")).mode & 0o777).to eq(0o755)
    expect(File).not_to exist(File.join(destination, ".env"))
    expect_preserved
    expect(File.read(code)).to eq("effective\n")
    expect(result.fetch("revision")).to eq(git("rev-parse", "HEAD", cwd: destination))
    expect(git("branch", "--show-current", cwd: destination)).to start_with("paid/local-snapshot/")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "preserves the dirty primary checkout and declares partial pinned adoption" do
    File.write(code, "pending local change\n")
    git("add", "app/code.rb")
    write("config/pending.rb", "unadopted configuration\n")
    index
    result = snapshot.capture_commit(destination, head)
    expect(File.read(File.join(destination, "app/code.rb"))).to eq("original\n")
    expect(File).not_to exist(File.join(destination, "config/pending.rb"))
    expect_preserved
    expect(result).to include("revision" => head, "capture_mode" => "commit", "primary_deployment_revision" => nil,
      "excluded_primary_changes" => %w[app/code.rb config/pending.rb])
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "rejects unpinned or missing revisions before creating a worktree" do
    [ "HEAD", "--help", "a" * 40, "bad" ].each do |revision|
      expect { snapshot.capture_commit(destination, revision) }.to raise_error(error)
      expect_discarded
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "rejects primary changes during pinned checkout hooks" do
    hook("post-checkout", "printf changed > #{Shellwords.escape(code)}")
    expect { snapshot.capture_commit(destination, head) }.to raise_error(error, /changed/)
    expect_discarded
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "rejects a pinned source tree mutated by a checkout hook" do
    hook("post-checkout", 'printf changed > "$PWD/app/code.rb"')
    expect { snapshot.capture_commit(destination, head) }.to raise_error(error, /changed/)
    expect_discarded
  end

  it "captures tracked deletions" do
    File.unlink(code)
    snapshot.capture(destination)
    expect(File).not_to exist(File.join(destination, "app/code.rb"))
  end

  it "discards the registered snapshot and its branch" do
    snapshot.capture(destination)
    snapshot.discard(destination)
    expect_discarded
  end

  it "respects a failing normal commit hook" do
    hook("pre-commit", "exit 1")
    File.write(code, "changed\n")
    expect { snapshot.capture(destination) }.to raise_error(error)
    expect_discarded
  end

  it "detects a primary source race after commit hooks" do
    hook("pre-commit", "printf changed > #{Shellwords.escape(code)}")
    write("app/new.rb", "new\n")
    expect { snapshot.capture(destination) }.to raise_error(error, /changed/)
    expect_discarded
  end

  it "rejects secret-looking untracked files" do
    write("app/private.key", "fixture\n")
    expect { snapshot.capture(destination) }.to raise_error(error, /unsafe/)
  end

  it "captures untracked devcontainer source with its mode" do
    name = ".devcontainer/start-application.sh"
    script = write(name, "#!/bin/sh\nexec bin/setup\n", mode: 0o755)
    head
    index
    snapshot.capture(destination)
    expect(File.binread(File.join(destination, name))).to eq(File.binread(script))
    expect(File.stat(File.join(destination, name)).mode & 0o777).to eq(0o755)
    expect_preserved
  end

  it "fingerprints session notes while leaving them in the primary checkout" do
    note = write("in_progress_sessions.md", "TIA session\n")
    signature = snapshot.inputs.first
    expect(snapshot.capture(destination).fetch("excluded_operational_notes")).to eq([ "in_progress_sessions.md" ])
    expect(File).not_to exist(File.join(destination, "in_progress_sessions.md"))
    File.write(note, "updated TIA session\n")
    expect(snapshot.inputs.first).not_to eq(signature)
  end

  it "captures untracked migrations without changing the primary index" do
    path = write(migration, "class AddExample; end\n")
    head
    index
    expect(snapshot.capture(destination).fetch("files")).to include(migration)
    expect(File.binread(File.join(destination, migration))).to eq(File.binread(path))
    expect_preserved
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "fingerprints and excludes an untracked migration from a pinned capture" do
    path = write(migration, "class AddExample; end\n")
    signature = snapshot.inputs.first
    index
    result = snapshot.capture_commit(destination, head)
    expect(result.fetch("excluded_primary_changes")).to eq([ migration ])
    expect(File).not_to exist(File.join(destination, "db"))
    expect(File.read(path)).to eq("class AddExample; end\n")
    expect_preserved
    File.write(path, "class ChangedExample; end\n")
    expect(snapshot.inputs.first).not_to eq(signature)
  end

  it "rejects an untracked migration symlink" do
    path = File.join(root, migration)
    FileUtils.mkdir_p(File.dirname(path))
    File.symlink(code, path)
    expect { snapshot.inputs }.to raise_error(error, /symlink/)
  end

  it "rejects an edited symlink to external data" do
    File.symlink("/etc/passwd", File.join(root, "app/new.rb"))
    expect { snapshot.capture(destination) }.to raise_error(error, /symlink/)
  end

  it "binds the existing primary deployment signal" do
    name = "app/services/trusted_measurements/deployment_signal.rb"
    write(name, File.binread(File.expand_path("../../../#{name}", __dir__)))
    result = snapshot.capture(destination)
    expect(result.fetch("primary_deployment_revision")).to eq(snapshot.deployment_identity)
    expect(result.fetch("primary_deployment_revision")).not_to eq(described_class.new(destination).deployment_identity)
  end

  it "defers oversized source before creating a worktree" do
    File.truncate(write("app/large.rb", ""), 17 * 1024**2)
    expect { snapshot.capture(destination) }.to raise_error(error)
    expect_discarded
  end

  it "declares untracked operational notes without copying them" do
    notes = %w[WORKLOG.md docs/auto-pick-unblock-queue-2026-11-14.md]
    notes.each { |name| write(name, "operator notes\n") }
    expect(snapshot.capture(destination).fetch("excluded_operational_notes")).to match_array(notes)
    notes.each do |name|
      expect(File).to exist(File.join(root, name))
      expect(File).not_to exist(File.join(destination, name))
    end
  end

  it "cleans the unadmitted worktree after failing checkout hooks in either mode" do
    hook("post-checkout", "exit 1")
    expect { snapshot.capture(destination) }.to raise_error(error)
    expect_discarded
    expect { snapshot.capture_commit(destination, head) }.to raise_error(error)
    expect_discarded
  end

  it "preserves a pre-existing snapshot when creation fails" do
    result = snapshot.capture(destination)
    expect { snapshot.capture(destination) }.to raise_error(error)
    expect(git("rev-parse", "HEAD", cwd: destination)).to eq(result.fetch("revision"))
  end

  it "keeps the Python caller's fingerprint and receipts compatible without sending source bytes" do
    write("app/new.rb", "fixture-content\n")
    program = <<~PYTHON
      import json, sys
      from dev_worker_snapshot import SourceSnapshot
      snapshot = SourceSnapshot(sys.argv[1])
      signature, paths = snapshot.inputs()
      receipt = snapshot.capture(sys.argv[2])
      snapshot.discard(sys.argv[2])
      print(json.dumps([signature, list(paths), receipt]))
    PYTHON
    environment = { "PYTHONPATH" => File.expand_path("../../../bin/lib", __dir__), "PYTHONDONTWRITEBYTECODE" => "1" }
    output, status = Open3.capture2e(environment, "python3", "-c", program, root, destination)
    expect(status).to be_success, output
    signature, paths, receipt = JSON.parse(output)
    expect(signature).to eq(snapshot.inputs.first)
    expect(paths).to eq([ "app/new.rb" ])
    expect(receipt).to include("primary_signature" => signature, "files" => paths)
    expect_discarded
  end
end
