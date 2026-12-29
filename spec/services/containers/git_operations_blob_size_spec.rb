# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe Containers::GitOperations do
  include_context "with stable project"

  let(:agent_run) { create(:agent_run, :running, project: project, branch_name: "repair") }
  let(:container_service) { instance_double(Containers::Provision) }
  let(:git_ops) { described_class.new(container_service: container_service, agent_run: agent_run) }
  let(:repository) { Dir.mktmpdir("paid-blob-limit") }

  around do |example|
    example.run
  ensure
    FileUtils.remove_entry(repository)
  end

  before do
    git("init", "-q", "-b", "repair")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.test")
    git("commit", "--allow-empty", "-qm", "base")
    git("init", "--bare", "-q", File.join(repository, ".git/remote.git"))
    git("remote", "add", "origin", File.join(repository, ".git/remote.git"))
    agent_run.update!(base_commit_sha: git("rev-parse", "HEAD"), expected_remote_head_sha: git("rev-parse", "HEAD"))
    allow(container_service).to receive(:execute) do |command, **|
      stdout, stderr, status = Open3.capture3(*command, chdir: repository)
      stdout = Containers::Provision.allocate.send(:normalize_output_chunk, stdout)
      if status.success?
        Containers::Provision::Result.success(stdout: stdout, stderr: stderr, exit_code: status.exitstatus)
      else
        Containers::Provision::Result.failure(error: "fixture command failed", stdout: stdout, stderr: stderr, exit_code: status.exitstatus)
      end
    end
  end

  it "rejects a 200 MiB binary with few files while retaining mixed source work" do # @spec CONTAINER-RUNTIME-091
    write_blob("tmp_build/testfile", 209_715_200)
    File.write(File.join(repository, "repair.rb"), "def repaired = true\n")
    git("add", "--", ".")
    index = git("write-tree")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /104857600/)
    expect(git("rev-parse", "HEAD")).to eq(agent_run.base_commit_sha)
    expect(git("write-tree")).to eq(index)
    expect(File.read(File.join(repository, "repair.rb"))).to eq("def repaired = true\n")
  end

  [ 104_857_599, 104_857_600 ].each do |size|
    it "accepts a binary blob of #{size} bytes" do # @spec CONTAINER-RUNTIME-091
      write_blob("asset", size)

      expect(git_ops.commit_uncommitted_changes).to be(true)
      expect(git("cat-file", "-s", "HEAD:asset")).to eq(size.to_s)
    end
  end

  it "rejects limit plus one through byte-safe paths without running inspection filters" do # @spec CONTAINER-RUNTIME-091
    path = "-odd\tline\n\xFF$(touch injected)".b
    write_blob(path, 104_857_601)
    git("add", "--", path)
    git("config", "diff.evil.textconv", "touch injected")
    File.write(File.join(repository, ".gitattributes"), "* diff=evil\n")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /104857601/)
    expect(File.exist?(File.join(repository, "injected"))).to be(false)
    expect(git("rev-parse", "HEAD")).to eq(agent_run.base_commit_sha)
  end

  it "permits deletion of an oversized tracked blob and ordinary source with an LFS pointer" do # @spec CONTAINER-RUNTIME-091
    write_blob("old", 104_857_601)
    git("add", "--", "old")
    git("commit", "-qm", "old artifact")
    File.delete(File.join(repository, "old"))
    File.write(File.join(repository, "source.rb"), "puts :ok\n")
    pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:#{'a' * 64}\nsize 209715200\n"
    File.write(File.join(repository, "asset"), pointer)

    expect(git_ops.commit_uncommitted_changes).to be(true)
    expect(git("show", "HEAD:asset")).to eq(pointer.strip)
    expect(git("ls-tree", "--name-only", "HEAD")).not_to include("old")
  end

  %i[push_branch push_force_with_lease].each do |method|
    it "blocks #{method} for an intermediate oversized blob and retains the exact result" do # @spec PR-BRANCH-PUBLISH-015
      write_blob("tmp_build/testfile", 104_857_601)
      git("add", "--", ".")
      git("commit", "-qm", "artifact")
      git("rm", "--", "tmp_build/testfile")
      git("commit", "-qm", "remove artifact")
      head = git("rev-parse", "HEAD")
      expect(container_service).not_to receive(:execute).with(array_including("git", "push"), anything)

      expect { git_ops.public_send(method) }.to raise_error(described_class::PushError, /104857601/)
      expect(agent_run.reload.unpublished_result_commit_sha).to eq(head)
      expect(agent_run.result_commit_sha).to be_nil
      expect(git("rev-parse", "HEAD")).to eq(head)
      expect(agent_run.expected_remote_head_sha).to eq(agent_run.base_commit_sha)
    end
  end

  it "publishes ordinary source through the guarded network boundary" do # @spec PR-BRANCH-PUBLISH-015
    File.write(File.join(repository, "source.rb"), "puts :ok\n")
    expect(git_ops.commit_uncommitted_changes).to be(true)
    head = git("rev-parse", "HEAD")

    expect(git_ops.push_branch).to eq(head)
    expect(git("--git-dir=.git/remote.git", "rev-parse", "refs/heads/repair")).to eq(head)
    expect(agent_run.reload.result_commit_sha).to eq(head)
    expect(agent_run.unpublished_result_commit_sha).to be_nil
  end

  it "bounds rejection to three object IDs without exposing paths or contents" do # @spec CONTAINER-RUNTIME-091
    5.times do |index|
      write_blob("private-path-#{index}", 104_857_601 + index)
    end

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error) do |error|
      expect(error.message.scan(/[a-f0-9]{40} [0-9]+/).size).to eq(3)
      expect(error.message).not_to include("private-path", "retry")
      expect(error.message.bytesize).to be < 1000
    end
    expect(git("rev-parse", "HEAD")).to eq(agent_run.base_commit_sha)
  end

  it "stops publication when a recorded baseline is missing without changing published evidence" do # @spec PR-BRANCH-PUBLISH-015
    agent_run.update!(result_commit_sha: "a" * 40)
    expect(container_service).not_to receive(:execute).with(array_including("git", "push"), anything)

    expect { git_ops.push_branch }.to raise_error(described_class::PushError, /metadata/)
    expect(agent_run.reload.result_commit_sha).to eq("a" * 40)
    expect(agent_run.unpublished_result_commit_sha).to eq(git("rev-parse", "HEAD"))
  end

  it "fails closed when the object inventory exceeds its budget" do # @spec CONTAINER-RUNTIME-091
    stub_const("Containers::ValidateGitBlobs::MAX_OBJECTS", 2)
    3.times { |index| File.write(File.join(repository, "source-#{index}.rb"), "puts #{index}\n") }

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /budget/)
    expect(git("rev-parse", "HEAD")).to eq(agent_run.base_commit_sha)
  end

  it "fails closed with bounded diagnostics when metadata is unavailable" do # @spec CONTAINER-RUNTIME-091
    File.write(File.join(repository, "source.rb"), "puts :ok\n")
    failure = Containers::Provision::Result.failure(error: "secret payload", stdout: "secret payload" * 1000, stderr: "secret payload", exit_code: 1)
    allow(container_service).to receive(:execute).with(array_including("paid-git-blobs"), timeout: 30, stream: false).and_return(failure)

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error) do |error|
      expect(error.message).to include("metadata")
      expect(error.message).not_to include("secret payload", "retry")
      expect(error.message.bytesize).to be < 1000
    end
    expect(git("rev-parse", "HEAD")).to eq(agent_run.base_commit_sha)
  end

  it "retains publication evidence when metadata inspection times out" do # @spec PR-BRANCH-PUBLISH-015
    allow(container_service).to receive(:execute)
      .with(array_including("paid-git-blobs"), timeout: 30, stream: false)
      .and_raise(Containers::Provision::TimeoutError, "untrusted diagnostic")
    expect(container_service).not_to receive(:execute).with(array_including("git", "push"), anything)

    expect { git_ops.push_branch }.to raise_error(described_class::PushError, /metadata/)
    expect(agent_run.reload.unpublished_result_commit_sha).to eq(git("rev-parse", "HEAD"))
    expect(agent_run.result_commit_sha).to be_nil
  end

  it "measures a staged symlink rather than following its target" do # @spec CONTAINER-RUNTIME-091
    write_blob(".git/large-target", 104_857_601)
    File.symlink(".git/large-target", File.join(repository, "link"))

    expect(git_ops.commit_uncommitted_changes).to be(true)
    expect(git("cat-file", "-s", "HEAD:link")).to eq("17")
  end

  [ "", "ok\ntruncated", "a" * 40 + " " + "9" * 1000 + "\n" ].each do |output|
    it "rejects incomplete or malformed inspection output of #{output.bytesize} bytes" do # @spec CONTAINER-RUNTIME-091
      File.write(File.join(repository, "source.rb"), "puts :ok\n")
      result = Containers::Provision::Result.failure(error: "invalid", stdout: output, stderr: "", exit_code: 65)
      allow(container_service).to receive(:execute)
        .with(array_including("paid-git-blobs"), timeout: 30, stream: false).and_return(result)

      expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /metadata/)
      expect(git("rev-parse", "HEAD")).to eq(agent_run.base_commit_sha)
    end
  end

  def git(*args)
    stdout, stderr, status = Open3.capture3("git", *args, chdir: repository)
    raise stderr unless status.success?

    stdout.strip
  end

  def write_blob(path, size)
    destination = File.join(repository, path)
    FileUtils.mkdir_p(File.dirname(destination))
    File.open(destination, "wb") { |file| file.truncate(size) }
  end
end
