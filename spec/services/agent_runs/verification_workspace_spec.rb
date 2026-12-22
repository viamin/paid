# frozen_string_literal: true

require "rails_helper"
require "open3"

RSpec.describe AgentRuns::VerificationWorkspace do # @spec LIVE-PREVIEW-010
  let(:repo_path) { Dir.mktmpdir("verification-workspace") }
  let(:environment) { instance_double(Containers::Provision) }
  let(:workspace) { described_class.new(execution_environment: environment, repo_path: repo_path) }

  before do
    allow(environment).to receive(:execute) do |command, **_options|
      stdout, stderr, status = Open3.capture3(*command)
      Containers::Provision::Result.new(success: status.success?, data: { stdout: stdout, stderr: stderr, exit_code: status.exitstatus })
    end
    FileUtils.mkdir_p(File.join(repo_path, "tmp"))
  end

  after { FileUtils.remove_entry(repo_path) }

  def stub_git(body)
    path = File.join(repo_path, "fixture-git")
    File.write(path, "#!/usr/bin/python3\n#{body}\n")
    File.chmod(0o700, path)
    stub_const("#{described_class}::SCRIPT", described_class::SCRIPT.sub('"/usr/bin/git"', path.to_json))
  end

  it "bounds a stalled Git blob read before the outer execution timeout" do
    stub_git("import time\ntime.sleep(2)\nprint('blob')")
    stub_const("#{described_class}::SCRIPT", described_class::SCRIPT.sub("GIT_TIMEOUT = 10", "GIT_TIMEOUT = 0.1"))

    expect(workspace.blob_digest("a" * 40, "file.txt")).to eq(:unavailable)
    expect(workspace.blob_digest("a" * 40, "another.txt")).to eq(:unavailable)
    expect(environment).to have_received(:execute).once
  end

  it "distinguishes an absent committed path from an unavailable revision" do
    [ [ "init", "--quiet" ], [ "-c", "user.email=test@example.test", "-c", "user.name=Test",
      "commit", "--allow-empty", "--quiet", "-m", "Fixture" ] ].each do |arguments|
      _output, error, status = Open3.capture3("git", "-C", repo_path, *arguments)
      raise error unless status.success?
    end
    revision = Open3.capture3("git", "-C", repo_path, "rev-parse", "HEAD").first.strip

    expect(workspace.blob_digest(revision, "missing.txt")).to be_nil
    expect(workspace.blob_digest("a" * 40, "missing.txt")).to eq(:unavailable)
  end

  it "scopes Git trust to the workspace and disables all network fetching" do
    output = File.join(repo_path, "git-environment.json")
    stub_git(<<~PYTHON)
      import json, os, sys
      with open(#{output.to_json}, 'w') as file:
          json.dump({'policy': {key: os.environ.get(key) for key in ('GIT_NO_LAZY_FETCH', 'GIT_ALLOW_PROTOCOL')},
                     'arguments': sys.argv[1:]}, file)
      print('a' * 40)
    PYTHON

    expect(workspace.head).to eq("a" * 40)
    environment = JSON.parse(File.read(output))
    expect(environment.fetch("policy")).to include("GIT_NO_LAZY_FETCH" => "1", "GIT_ALLOW_PROTOCOL" => "")
    expect(environment.fetch("arguments")).to include("safe.directory=#{repo_path}")
    expect(environment.fetch("arguments")).not_to include("safe.directory=*")
  end

  it "bounds a stalled missing-path check by the same Git deadline" do
    stub_git("import sys, time\nif 'show' in sys.argv: sys.exit(1)\ntime.sleep(2)")
    stub_const("#{described_class}::SCRIPT", described_class::SCRIPT.sub("GIT_TIMEOUT = 10", "GIT_TIMEOUT = 0.1"))

    expect(workspace.blob_digest("a" * 40, "missing.txt")).to eq(:unavailable)
    expect(workspace.blob_digest("a" * 40, "another.txt")).to eq(:unavailable)
    expect(environment).to have_received(:execute).once
  end

  it "reads a bounded receipt through the execution environment" do
    File.write(File.join(repo_path, "tmp/result.json"), '{"status":"skipped"}')

    result = workspace.read("tmp/result.json", limit: 128)

    expect(result).to include("state" => "present", "content" => '{"status":"skipped"}')
    expect(environment).to have_received(:execute).with(array_including("/usr/bin/python3", "-I"), timeout: 15, stream: false).once
  end

  it "distinguishes missing, oversized and nonregular files" do
    File.write(File.join(repo_path, "tmp/large"), "x" * 129)
    File.mkfifo(File.join(repo_path, "tmp/fifo"))

    expect(workspace.read("tmp/missing", limit: 128)["state"]).to eq("missing")
    expect(workspace.read("tmp/large", limit: 128)["state"]).to eq("too_large")
    expect(workspace.read("tmp/fifo", limit: 128)["state"]).to eq("inaccessible")
  end

  it "rejects traversal and symlinked paths, including intermediate directories" do
    File.symlink("/etc/passwd", File.join(repo_path, "tmp/link"))
    File.symlink("/etc", File.join(repo_path, "escape"))

    [ "../outside", "/etc/passwd", "tmp/link", "escape/passwd" ].each do |path|
      expect(workspace.read(path, limit: 128)["state"]).to eq("inaccessible")
    end
  end

  it "bounds log tails without reading the whole file" do
    File.write(File.join(repo_path, "tmp/log"), "old\n" * 1000 + "new\n")

    result = workspace.read("tmp/log", limit: 4, tail: true)

    expect(result).to include("state" => "present", "content" => "new\n", "size" => 4004)
  end

  it "reports transport failure without falling back to local files" do
    File.write(File.join(repo_path, "tmp/result.json"), '{"status":"passed"}')
    allow(environment).to receive(:execute).and_raise(IOError, "transport failed")

    expect(workspace.read("tmp/result.json", limit: 128)).to eq("state" => "unavailable")
    expect(workspace.stat("tmp/result.json")).to eq("state" => "unavailable")
    expect(environment).to have_received(:execute).once
  end
end
