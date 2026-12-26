# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"
require "fileutils"

RSpec.describe Containers::GitOperations do
  # @spec CONTAINER-RUNTIME-087
  include_context "with stable project"

  let(:agent_run) { build_stubbed(:agent_run, project: project, focus: "merge_conflict", source_pull_request_number: 17) }
  let(:container_service) { instance_double(Containers::Provision) }
  let(:git_ops) { described_class.new(container_service: container_service, agent_run: agent_run) }
  let(:client) { instance_double(GithubClient) }

  let(:fixture) { { repository: Dir.mktmpdir("paid-merge-import") } }

  around do |example|
    example.run
  ensure
    FileUtils.remove_entry(fixture.fetch(:repository))
  end

  before do
    allow(project).to receive(:client).and_return(client)
    allow(agent_run).to receive(:effective_runner_record).and_return(nil)
    allow(ConventionalCommitTitle).to receive(:for_issue).and_return("chore: preserve merge")
    identity = Github::BotIdentity.new(app_slug: "paid-agents", name: "Paid Agent", email: "paid-agents@example.test")
    allow(Github::BotIdentity).to receive(:for_git).and_return(identity)
    allow(container_service).to receive(:execute) do |command, **|
      stdout, stderr, status = Bundler.with_unbundled_env do
        Open3.capture3(*command, chdir: fixture.fetch(:repository))
      end
      stdout = Containers::Provision.allocate.send(:normalize_output_chunk, stdout)
      if status.success?
        Containers::Provision::Result.success(stdout: stdout, stderr: stderr, exit_code: status.exitstatus)
      else
        Containers::Provision::Result.failure(error: "fixture command failed", stdout: stdout, stderr: stderr, exit_code: status.exitstatus)
      end
    end
  end

  it "commits a resolved merge with more upstream paths than the unchanged limit" do # @spec CONTAINER-RUNTIME-087
    build_merge

    expect(git_ops.commit_uncommitted_changes).to be(true)

    expect(git("show", "-s", "--format=%P").split).to eq([ fixture[:feature_head], fixture[:incoming] ])
    expect(git("status", "--porcelain")).to be_empty
    expect(described_class::MAX_AUTO_COMMIT_FILES_BY_FOCUS.fetch("merge_conflict")).to eq(500)
  end

  it "recognizes an imported ancestor after the verified named base advances" do # @spec CONTAINER-RUNTIME-087
    build_merge
    fixture[:verified_base] = git("commit-tree", git("rev-parse", "#{fixture[:incoming]}^{tree}"), "-p", fixture[:incoming], "-m", "main advances")

    expect(git_ops.commit_uncommitted_changes).to be(true)
    expect(git("show", "-s", "--format=%P").split).to eq([ fixture[:feature_head], fixture[:incoming] ])
  end

  it "uses a source PR's named base rather than assuming the default branch" do # @spec CONTAINER-RUNTIME-087
    build_merge
    allow(client).to receive(:pull_request).with(project.full_name, 17).and_return(
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), base: { ref: "release/next" }))
    allow(client).to receive(:ref).with(project.full_name, "heads/release/next").and_return(
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), object: { sha: fixture[:verified_base] }))

    expect(git_ops.commit_uncommitted_changes).to be(true)
    expect(client).to have_received(:ref).with(project.full_name, "heads/release/next")
  end

  it "also verifies the default branch for a run without a source PR" do # @spec CONTAINER-RUNTIME-087
    build_merge
    agent_run.source_pull_request_number = nil
    agent_run.focus = nil

    expect(git_ops.commit_uncommitted_changes).to be(true)
    expect(client).to have_received(:default_branch_head).with(project.full_name)
  end

  it "counts mode-only agent changes to imported files" do # @spec CONTAINER-RUNTIME-087
    build_merge
    501.times { |index| File.chmod(0o755, File.join(fixture.fetch(:repository), "lib/upstream_#{index}.rb")) }
    git("add", "-A")

    expect(git("diff", "--cached", "--summary", fixture[:incoming], "--")).to include("mode change")
    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "retains the ordinary count when the provider returns no base commit" do # @spec CONTAINER-RUNTIME-087
    build_merge
    allow(client).to receive(:ref) do
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), object: { sha: nil })
    end

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "refuses an older parent when provider ancestry is unavailable" do # @spec CONTAINER-RUNTIME-087
    build_merge
    fixture[:verified_base] = git("commit-tree", git("rev-parse", "#{fixture[:incoming]}^{tree}"), "-p", fixture[:incoming], "-m", "main advances")
    allow(client).to receive(:compare).and_raise(GithubClient::Error, "unavailable")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "refuses publication when the verified-parent index comparison fails" do # @spec CONTAINER-RUNTIME-087
    build_merge
    unavailable = Containers::Provision::Result.failure(error: "comparison unavailable", stdout: "", stderr: "", exit_code: 1)
    allow(container_service).to receive(:execute)
      .with(array_including("paid-git-paths", fixture[:incoming]), timeout: nil, stream: false).and_return(unavailable)
    before = git("diff", "--cached", "--raw")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error)
    expect(git("diff", "--cached", "--raw")).to eq(before)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "still rejects too many agent edits to imported files" do # @spec CONTAINER-RUNTIME-087
    build_merge
    501.times { |index| write("lib/upstream_#{index}.rb", "agent edit\n") }
    git("add", "-A")
    before = git("diff", "--cached", "--raw")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(git("diff", "--cached", "--raw")).to eq(before)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "keeps the ordinary file limit when no merge is in progress" do # @spec CONTAINER-RUNTIME-087
    build_merge
    File.delete(File.join(fixture.fetch(:repository), ".git/MERGE_HEAD"))

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "refuses to trust a forged local base ref and unrelated merge parent" do # @spec CONTAINER-RUNTIME-087
    build_merge
    foreign = git("commit-tree", git("rev-parse", "#{fixture[:incoming]}^{tree}"), "-p", fixture[:feature_head], "-m", "unrelated parent")
    git("update-ref", "refs/remotes/origin/main", foreign)
    write(".git/MERGE_HEAD", "#{foreign}\n")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(File.read(File.join(fixture.fetch(:repository), ".git/MERGE_HEAD"))).to eq("#{foreign}\n")
  end

  it "preserves the merge and staged work when provider verification is unavailable" do # @spec CONTAINER-RUNTIME-087
    build_merge
    allow(client).to receive(:ref).and_raise(GithubClient::Error, "unavailable")
    before = git("diff", "--cached", "--raw")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(git("diff", "--cached", "--raw")).to eq(before)
    expect(File.read(File.join(fixture.fetch(:repository), ".git/MERGE_HEAD"))).to eq("#{fixture[:incoming]}\n")
  end

  it "preserves the merge and staged work when provider transport verification is unavailable" do # @spec CONTAINER-RUNTIME-087
    build_merge
    allow(client).to receive(:ref).and_raise(Faraday::ConnectionFailed, "unavailable")
    before = git("diff", "--cached", "--raw")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(git("diff", "--cached", "--raw")).to eq(before)
    expect(File.read(File.join(fixture.fetch(:repository), ".git/MERGE_HEAD"))).to eq("#{fixture[:incoming]}\n")
  end

  it "refuses ambiguous merge-parent metadata" do # @spec CONTAINER-RUNTIME-087
    build_merge
    write(".git/MERGE_HEAD", "#{fixture[:incoming]}\n#{fixture[:feature_head]}\n")

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /Auto-commit rejected/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "still rejects a forbidden artifact even when it exactly matches verified main" do # @spec CONTAINER-RUNTIME-087
    build_merge(extra: { "database.sqlite3" => "artifact" })

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /forbidden artifact/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "still validates an imported lockfile before publishing" do # @spec CONTAINER-RUNTIME-087
    build_merge(extra: { "Gemfile" => 'source "https://rubygems.org"', "Gemfile.lock" => invalid_lockfile })

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /lockfile metadata/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  it "checks artifacts staged while provider verification is running" do # @spec CONTAINER-RUNTIME-087
    build_merge
    allow(client).to receive(:ref).with(project.full_name, "heads/main") do
      write("late.sqlite3", "artifact")
      git("add", "--", "late.sqlite3")
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), object: { sha: fixture[:verified_base] })
    end

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /forbidden artifact/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
    expect(File).to exist(File.join(fixture.fetch(:repository), "late.sqlite3"))
  end

  it "refuses a merge parent changed during provider verification" do # @spec CONTAINER-RUNTIME-087
    build_merge
    foreign = git("commit-tree", git("rev-parse", "#{fixture[:incoming]}^{tree}"), "-p", fixture[:feature_head], "-m", "foreign parent")
    allow(client).to receive(:ref).with(project.full_name, "heads/main") do
      write(".git/MERGE_HEAD", "#{foreign}\n")
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), object: { sha: fixture[:verified_base] })
    end

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
    expect(File.read(File.join(fixture.fetch(:repository), ".git/MERGE_HEAD"))).to eq("#{foreign}\n")
  end

  it "checks lockfiles staged while provider verification is running" do # @spec CONTAINER-RUNTIME-087
    build_merge
    allow(client).to receive(:ref).with(project.full_name, "heads/main") do
      write("Gemfile", 'source "https://rubygems.org"')
      write("Gemfile.lock", invalid_lockfile)
      git("add", "--", "Gemfile", "Gemfile.lock")
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), object: { sha: fixture[:verified_base] })
    end

    expect { git_ops.commit_uncommitted_changes }.to raise_error(described_class::Error, /lockfile metadata/)
    expect(git("rev-parse", "HEAD")).to eq(fixture[:feature_head])
  end

  def invalid_lockfile
    "GEM\n  remote: https://rubygems.org/\n  specs:\n    prism (2.1.0)\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n  prism\n\nCHECKSUMS\n  prism (2.1.0) sha256=invalid\n\nBUNDLED WITH\n   4.0.14\n"
  end

  def build_merge(extra: {})
    git("init", "--quiet", "--initial-branch=main")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.test")
    write("conflict.txt", "base\n")
    git("add", "-A")
    git("commit", "--quiet", "-m", "base")
    git("checkout", "--quiet", "-b", "feature")
    write("conflict.txt", "feature\n")
    write("feature.txt", "feature\n")
    git("add", "-A")
    git("commit", "--quiet", "-m", "feature")
    fixture[:feature_head] = git("rev-parse", "HEAD")
    git("checkout", "--quiet", "main")
    write("conflict.txt", "incoming\n")
    501.times { |index| write("lib/upstream_#{index}.rb", "upstream\n") }
    extra.each { |path, content| write(path, content) }
    git("add", "-A")
    git("commit", "--quiet", "-m", "incoming")
    fixture[:incoming] = fixture[:verified_base] = git("rev-parse", "HEAD")
    git("checkout", "--quiet", "feature")
    _stdout, stderr, status = Open3.capture3("git", "merge", "--no-ff", "--no-commit", "main", chdir: fixture.fetch(:repository))
    raise "Fixture must produce a conflict: #{stderr}" unless status.exitstatus == 1

    write("conflict.txt", "resolved\n")
    git("add", "--", "conflict.txt")
    allow(client).to receive(:pull_request).with(project.full_name, 17) do
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), base: { ref: "main" })
    end
    allow(client).to receive(:ref).with(project.full_name, "heads/main") do
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), object: { sha: fixture[:verified_base] })
    end
    allow(client).to receive(:default_branch_head).with(project.full_name) { { branch: "main", sha: fixture[:verified_base] } }
    allow(client).to receive(:compare) do |_repository, incoming, base|
      common = git("merge-base", incoming, base)
      status = incoming == base ? "identical" : (common == incoming ? "ahead" : "diverged")
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.test"), status: status, merge_base_commit: { sha: common })
    end
  end

  def git(*arguments)
    stdout, stderr, status = Open3.capture3("git", *arguments, chdir: fixture.fetch(:repository))
    raise "Fixture Git failed: #{stderr}" unless status.success?

    stdout.strip
  end

  def write(path, content)
    target = File.join(fixture.fetch(:repository), path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end
end
