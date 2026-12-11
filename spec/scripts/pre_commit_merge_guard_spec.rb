# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "../support/exec_tmpdir"

# @spec REPO-SECRET-SCAN-005
RSpec.describe "pre-commit verified merge guard" do # rubocop:disable RSpec/DescribeClass
  include ExecTmpdir

  it "excludes verified upstream content while scanning the complete staged index" do
    in_merge_fixture do |dir, parent|
      before = staged_paths(dir)
      _, stderr, status = run_hook(dir, parent: parent)

      expect(status.success?).to be(true), stderr
      expect(hook_order(dir)).to eq([ "secret-scan --staged", "lint --staged" ])
      expect(File.binread(File.join(dir, "scanned-paths")).split("\0")).to match_array(before)
      expect(staged_paths(dir)).to match_array(before)
      expect(File.read(File.join(dir, ".git", "MERGE_HEAD")).strip).to eq(parent)
    end
  end

  it "accepts a parent whose ancestry the provider confirms against the newer canonical tip" do
    in_merge_fixture do |dir, parent|
      _, stderr, status = run_hook(dir, parent: parent, mode: "ancestor")

      expect(status.success?).to be(true), stderr
      expect(File.read(File.join(dir, "provider.log"))).to include("/compare/#{parent}...")
    end
  end

  it "still blocks on a staged secret before linting after excluding upstream imports" do
    in_merge_fixture(secret_scan_status: 1) do |dir, parent|
      _, _, status = run_hook(dir, parent: parent)

      expect(status.success?).to be(false)
      expect(hook_order(dir)).to eq([ "secret-scan --staged" ])
    end
  end

  it "retains the ordinary count without a merge parent" do
    in_merge_fixture do |dir, parent|
      File.delete(File.join(dir, ".git", "MERGE_HEAD"))
      _, _, status = run_hook(dir, parent: parent)

      expect(status.success?).to be(false)
      expect(File.exist?(File.join(dir, "provider.log"))).to be(false)
      expect(hook_order(dir)).to be_empty
    end
  end

  it "refuses ambiguous merge-parent evidence" do
    in_merge_fixture do |dir, parent|
      File.write(File.join(dir, ".git", "MERGE_HEAD"), "#{parent}\n#{parent}\n")
      _, _, status = run_hook(dir, parent: parent)

      expect(status.success?).to be(false)
      expect(File.exist?(File.join(dir, "provider.log"))).to be(false)
    end
  end

  it "retains the ordinary count when the provider is unavailable" do
    in_merge_fixture do |dir, parent|
      stdout, _, status = run_hook(dir, parent: parent, mode: "unavailable")

      expect(status.success?).to be(false)
      expect(stdout).to include("5 files (limit: 2)")
      expect(hook_order(dir)).to be_empty
    end
  end

  it "does not substitute a local tracking ref for canonical ancestry" do
    in_merge_fixture do |dir, parent|
      git(dir, "update-ref", "refs/remotes/origin/main", parent)
      _, _, status = run_hook(dir, parent: parent, mode: "unrelated")

      expect(status.success?).to be(false)
      expect(hook_order(dir)).to be_empty
    end
  end

  it "counts authored conflict resolutions and newly staged files" do
    in_merge_fixture do |dir, parent|
      %w[authored-one authored-two].each { |name| File.write(File.join(dir, name), "authored\n") }
      git(dir, "add", "--", "authored-one", "authored-two")
      stdout, _, status = run_hook(dir, parent: parent)

      expect(status.success?).to be(false)
      expect(stdout).to include("4 files (limit: 2)")
      expect(hook_order(dir)).to be_empty
    end
  end

  it "counts an indexed executable-mode change to an upstream file" do
    in_merge_fixture do |dir, parent|
      File.chmod(0o755, File.join(dir, "upstream-one"))
      git(dir, "add", "--", "upstream-one")
      stdout, _, status = run_hook(dir, parent: parent)

      expect(status.success?).to be(false)
      expect(stdout).to include("3 files (limit: 2)")
      expect(hook_order(dir)).to be_empty
    end
  end

  it "refreshes staged paths after provider I/O" do
    in_merge_fixture do |dir, parent|
      stdout, _, status = run_hook(dir, parent: parent, mode: "late_paths")

      expect(status.success?).to be(false)
      expect(stdout).to include("4 files (limit: 2)")
      expect(staged_paths(dir)).to include("late-one", "late-two")
      expect(hook_order(dir)).to be_empty
    end
  end

  it "refuses a parent changed during provider I/O" do
    in_merge_fixture do |dir, parent|
      _, _, status = run_hook(dir, parent: parent, mode: "changed_parent")

      expect(status.success?).to be(false)
      expect(File.read(File.join(dir, ".git", "MERGE_HEAD")).strip).to eq("f" * 40)
      expect(hook_order(dir)).to be_empty
    end
  end

  it "refreshes the ordinary count even when the provider rejects ancestry" do
    in_merge_fixture do |dir, parent|
      stdout, _, status = run_hook(dir, parent: parent, mode: "unrelated_late_paths")

      expect(status.success?).to be(false)
      expect(stdout).to include("7 files (limit: 2)")
      expect(staged_paths(dir)).to include("late-one", "late-two")
      expect(hook_order(dir)).to be_empty
    end
  end

  it "does not exempt staged deletions from the existing limit" do
    in_merge_fixture do |dir, parent|
      stdout, _, status = run_hook(dir, parent: parent, limit: 1)

      expect(status.success?).to be(false)
      expect(stdout).to include("2 files (limit: 1)")
      expect(staged_paths(dir)).to include("obsolete")
    end
  end

  it "retains the ordinary count for malformed provider evidence" do
    in_merge_fixture do |dir, parent|
      stdout, _, status = run_hook(dir, parent: parent, mode: "malformed")

      expect(status.success?).to be(false)
      expect(stdout).to include("5 files (limit: 2)")
      expect(hook_order(dir)).to be_empty
    end
  end

  it "does not accept canonical metadata for another repository URL" do
    in_merge_fixture do |dir, parent|
      _, _, status = run_hook(dir, parent: parent, mode: "wrong_url")

      expect(status.success?).to be(false)
      expect(hook_order(dir)).to be_empty
    end
  end

  it "does not redirect provider verification to a host supplied in response metadata" do
    in_merge_fixture do |dir, parent|
      stdout, _, status = run_hook(dir, parent: parent, mode: "wrong_host")

      expect(status.success?).to be(false)
      expect(stdout).to include("5 files (limit: 2)")
      expect(File.read(File.join(dir, "provider.log"))).not_to include("/git/ref/")
      expect(hook_order(dir)).to be_empty
    end
  end

  it "retains the ordinary count for malformed nested provider metadata" do
    in_merge_fixture do |dir, parent|
      stdout, _, status = run_hook(dir, parent: parent, mode: "nested")

      expect(status.success?).to be(false)
      expect(stdout).to include("5 files (limit: 2)")
      expect(hook_order(dir)).to be_empty
    end
  end

  it "bounds a stalled provider lookup without weakening the count" do
    in_merge_fixture do |dir, parent|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      _, _, status = run_hook(dir, parent: parent, mode: "timeout")

      expect(status.success?).to be(false)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 12
      expect(File.exist?(File.join(dir, "provider.log"))).to be(true)
      expect(hook_order(dir)).to be_empty
    end
  end

  def in_merge_fixture(secret_scan_status: 0)
    Dir.mktmpdir("pre-commit-merge-spec", exec_tmpdir) do |dir|
      git(dir, "init", "--initial-branch=main")
      git(dir, "config", "user.name", "Hook test")
      git(dir, "config", "user.email", "hook@example.test")
      %w[shared obsolete].each { |name| File.write(File.join(dir, name), "base\n") }
      git(dir, "add", "--", "shared", "obsolete")
      git(dir, "commit", "-m", "base")
      git(dir, "checkout", "-b", "feature")
      File.write(File.join(dir, "shared"), "feature\n")
      git(dir, "add", "--", "shared")
      git(dir, "commit", "-m", "feature")
      git(dir, "checkout", "main")
      File.write(File.join(dir, "shared"), "upstream\n")
      %w[upstream-one upstream-two upstream-three].each { |name| File.write(File.join(dir, name), "upstream\n") }
      git(dir, "add", "--", "shared", "upstream-one", "upstream-two", "upstream-three")
      git(dir, "rm", "--", "obsolete")
      git(dir, "commit", "-m", "upstream")
      parent = git(dir, "rev-parse", "HEAD").strip
      git(dir, "checkout", "feature")
      git(dir, "merge", "--no-commit", "--no-ff", "main", expected_status: 1)
      File.write(File.join(dir, "shared"), "resolved\n")
      git(dir, "add", "--", "shared")
      prepare_hook(dir, secret_scan_status: secret_scan_status)
      yield dir, parent
    end
  end

  def prepare_hook(dir, secret_scan_status:)
    root = File.expand_path("../..", __dir__)
    %w[.githooks bin stubbin].each { |name| FileUtils.mkdir_p(File.join(dir, name)) }
    FileUtils.cp(File.join(root, ".githooks/pre-commit"), File.join(dir, ".githooks/pre-commit"))
    helper = File.join(root, "bin/staged-file-count")
    FileUtils.cp(helper, File.join(dir, "bin/staged-file-count")) if File.exist?(helper)
    %w[secret-scan lint].each do |name|
      write_executable(File.join(dir, "bin", name), <<~BASH)
        #!/usr/bin/env bash
        printf '#{name} %s\\n' "$*" >> hook-order.log
        git diff --cached --name-only -z > scanned-paths
        exit #{name == "secret-scan" ? secret_scan_status : 0}
      BASH
    end
    write_executable(File.join(dir, "stubbin/gh"), provider_script)
  end

  def run_hook(dir, parent:, mode: "current", limit: 2)
    env = { "PATH" => "#{File.join(dir, 'stubbin')}:#{ENV.fetch('PATH')}", "PRE_COMMIT_MAX_FILES" => limit.to_s,
      "SKIP_FILE_COUNT_CHECK" => "0", "GH_TEST_PARENT" => parent, "GH_TEST_MODE" => mode,
      "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" }
    Open3.capture3(env, File.join(dir, ".githooks/pre-commit"), chdir: dir)
  end

  def git(dir, *args, expected_status: 0)
    stdout, stderr, status = Open3.capture3({ "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" },
      "git", "-C", dir, *args)
    raise "Fixture git failed: #{stderr}" unless status.exitstatus == expected_status

    stdout
  end

  def staged_paths(dir) = git(dir, "diff", "--cached", "--name-only", "-z").split("\0")

  def hook_order(dir)
    path = File.join(dir, "hook-order.log")
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def write_executable(path, source)
    File.write(path, source)
    FileUtils.chmod("+x", path)
  end

  def provider_script
    <<~'RUBY'
      #!/usr/bin/env ruby
      require "json"
      File.open("provider.log", "a") { |file| file.puts(JSON.generate(ARGV)) }
      mode = ENV.fetch("GH_TEST_MODE")
      exit 1 if mode == "unavailable"
      if mode == "timeout"
        Signal.trap("TERM") {}
        sleep 30
      end
      if mode == "malformed"
        puts "not-json"
      elsif ARGV.first == "repo"
        url = mode == "wrong_url" ? "https://github.com/another/repo" : "https://github.com/owner/repo"
        url = "https://untrusted.invalid/owner/repo" if mode == "wrong_host"
        ref = mode == "nested" ? nil : { name: "main" }
        puts JSON.generate(nameWithOwner: "owner/repo", defaultBranchRef: ref, url: url)
      elsif ARGV.fetch(1).include?("/git/ref/")
        if %w[late_paths unrelated_late_paths].include?(mode)
          %w[late-one late-two].each { |name| File.write(name, "late\n") }
          abort "fixture staging failed" unless system("git", "add", "--", "late-one", "late-two")
        elsif mode == "changed_parent"
          File.write(".git/MERGE_HEAD", "#{'f' * 40}\n")
        end
        tip = %w[ancestor unrelated unrelated_late_paths].include?(mode) ? "e" * 40 : ENV.fetch("GH_TEST_PARENT")
        puts JSON.generate(object: { sha: tip })
      else
        puts JSON.generate(status: mode == "ancestor" ? "ahead" : "diverged",
          merge_base_commit: { sha: ENV.fetch("GH_TEST_PARENT") })
      end
    RUBY
  end
end
