# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../support/exec_tmpdir"

# @spec REPO-DEPENDENCY-AUDIT-001, REPO-DEPENDENCY-AUDIT-002,
# @spec REPO-DEPENDENCY-AUDIT-006, REPO-DEPENDENCY-AUDIT-009,
# @spec REPO-DEPENDENCY-AUDIT-010, REPO-DEPENDENCY-AUDIT-011,
# @spec REPO-DEPENDENCY-AUDIT-012, REPO-DEPENDENCY-AUDIT-013,
# @spec REPO-DEPENDENCY-AUDIT-014, REPO-DEPENDENCY-AUDIT-015
RSpec.describe "bin/audit" do # rubocop:disable RSpec/DescribeClass
  include ExecTmpdir

  it "delegates to bin/yarn-audit-check after the other audit tools and only prints success when yarn audit passes" do
    # @spec REPO-DEPENDENCY-AUDIT-006
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir)

      stdout, _stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.success?).to be(true), -> { "stdout: #{stdout}" }
      expect(invocations(dir)).to eq([
        "secret-scan --repo",
        "brakeman --quiet --no-pager --exit-on-warn --exit-on-error",
        "bundler-audit ",
        "yarn-audit-check "
      ])
      expect(stdout).to include("All security checks passed.")
    end
  end

  it "fails the suite when bin/yarn-audit-check fails so a finding or scanner error never reports as passed" do
    # @spec REPO-DEPENDENCY-AUDIT-001, REPO-DEPENDENCY-AUDIT-002
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, codes: { "yarn-audit-check" => [ 1 ] })

      _stdout, _stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.success?).to be(false)
      expect(invocations(dir)).to include("yarn-audit-check ")
    end
  end

  it "stops after a completed finding without repeating the phases that already ran" do
    # @spec REPO-DEPENDENCY-AUDIT-011
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, codes: { "brakeman" => [ 1 ] })

      stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(1)
      expect(invocations(dir)).to eq([
        "secret-scan --repo",
        "brakeman --quiet --no-pager --exit-on-warn --exit-on-error"
      ])
      expect(stdout).not_to include("All security checks passed.")
      expect(stderr).to include("Brakeman")
    end
  end

  it "retries only the phase that did not complete and then finishes the run" do
    # @spec REPO-DEPENDENCY-AUDIT-012
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, codes: { "yarn-audit-check" => [ 2, 0 ] })

      stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.success?).to be(true), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
      expect(invocations(dir)).to eq([
        "secret-scan --repo",
        "brakeman --quiet --no-pager --exit-on-warn --exit-on-error",
        "bundler-audit ",
        "yarn-audit-check ",
        "yarn-audit-check "
      ])
      expect(stderr).to include("did not complete")
    end
  end

  it "fails the run when the retries of an incomplete phase are exhausted" do
    # @spec REPO-DEPENDENCY-AUDIT-012
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, codes: { "bundler-audit" => [ 2 ] })

      stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(2)
      expect(invocations(dir).count { |line| line.start_with?("bundler-audit") }).to eq(3)
      expect(invocations(dir)).not_to include("yarn-audit-check ")
      expect(stdout).not_to include("All security checks passed.")
      expect(stderr).to include("did not complete")
    end
  end

  it "terminates a scanner that exceeds the run's time budget and fails the run" do
    # @spec REPO-DEPENDENCY-AUDIT-012
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, scripts: { "secret-scan" => stalling_scanner(dir) })

      stdout, stderr, status, elapsed = run_with_budget(dir, script_path)

      expect(status.exitstatus).to eq(2)
      expect(elapsed).to be < 15
      expect(stdout).not_to include("All security checks passed.")
      expect(stderr).to include("time budget")
      expect(invocations(dir)).to eq([ "secret-scan --repo" ])
      expect(File.exist?(File.join(dir, "secret-scan.terminated"))).to be(true)
    end
  end

  it "stops without a retry when a phase reports a configuration error" do
    # @spec REPO-DEPENDENCY-AUDIT-011
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, codes: { "yarn-audit-check" => [ 3 ] })

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(3)
      expect(invocations(dir).count { |line| line.start_with?("yarn-audit-check") }).to eq(1)
      expect(stderr).to include("configuration")
    end
  end

  it "fails visibly without a retry when a phase fails with an unclassified status" do
    # @spec REPO-DEPENDENCY-AUDIT-013
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, codes: { "secret-scan" => [ 42 ] })

      stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(4)
      expect(invocations(dir).count { |line| line.start_with?("secret-scan") }).to eq(1)
      expect(stdout).not_to include("All security checks passed.")
      expect(stderr).to include("42")
    end
  end

  it "stops at the first failing phase when more than one phase would fail" do
    # @spec REPO-DEPENDENCY-AUDIT-011
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, codes: { "brakeman" => [ 1 ], "yarn-audit-check" => [ 1 ] })

      _stdout, _stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(1)
      expect(invocations(dir)).not_to include("yarn-audit-check ")
    end
  end

  it "cancels the running scanner and exits with the signal status instead of reporting success" do
    # @spec REPO-DEPENDENCY-AUDIT-015
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(
        dir,
        scripts: {
          "secret-scan" => <<~BASH
            printf '%s\\n' "secret-scan $*" >> "#{dir}/audit-invocations.log"
            printf 'ready\\n' > "#{dir}/secret-scan.ready"
            sleep 30
          BASH
        }
      )

      pid = Process.spawn(env(dir), script_path, chdir: dir, out: File::NULL, err: File::NULL)
      wait_for_file(File.join(dir, "secret-scan.ready"))
      Process.kill("TERM", pid)
      _pid, status = Process.waitpid2(pid)

      expect(status.exitstatus).to eq(143)
      expect(invocations(dir)).to eq([ "secret-scan --repo" ])
    end
  end

  it "re-runs every phase on a later invocation instead of reusing a result from an earlier run" do
    # @spec REPO-DEPENDENCY-AUDIT-014
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir)

      Open3.capture3(env(dir), script_path, chdir: dir)
      Open3.capture3(env(dir), script_path, chdir: dir)

      expect(invocations(dir).count { |line| line.start_with?("secret-scan") }).to eq(2)
      expect(invocations(dir).count { |line| line.start_with?("yarn-audit-check") }).to eq(2)
    end
  end

  it "refuses to reuse a completed phase when the tracked working tree changed during the run" do
    # @spec REPO-DEPENDENCY-AUDIT-014
    Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(
        dir,
        git: true,
        codes: { "yarn-audit-check" => [ 2 ] },
        scripts: {
          "yarn-audit-check" => <<~BASH
            printf '%s\\n' "yarn-audit-check $*" >> "#{dir}/audit-invocations.log"
            printf 'changed\\n' >> "#{dir}/tracked.txt"
            exit 2
          BASH
        }
      )

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(4)
      expect(stderr).to include("changed")
    end
  end

  %w[secret-scan brakeman bundler-audit yarn-audit-check].each do |phase|
    it "rejects changed inputs after a passing #{phase} phase" do
      # @spec REPO-DEPENDENCY-AUDIT-014
      Dir.mktmpdir("audit-spec", exec_tmpdir) do |dir|
        script_path = prepare_fixture(dir, git: true, scripts: {
          phase => <<~BASH
            #!/usr/bin/env bash
            printf '%s\\n' "#{phase} $*" >> "#{dir}/audit-invocations.log"
            printf 'changed\\n' >> "#{dir}/tracked.txt"
            exit 0
          BASH
        })

        stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

        expect(status.exitstatus).to eq(4)
        expect(stdout).not_to include("All security checks passed.")
        expect(stderr).to include("changed")
        expect(invocations(dir).map { |line| line.split.first }).to eq(components.take(components.index(phase) + 1))
      end
    end
  end

  def env(dir)
    {
      "PATH" => "#{File.join(dir, 'stubbin')}:#{ENV.fetch('PATH')}",
      "SECURITY_AUDIT_RETRY_DELAY_SECONDS" => "0"
    }
  end

  def invocations(dir)
    path = File.join(dir, "audit-invocations.log")
    return [] unless File.exist?(path)

    File.read(path).lines.map(&:chomp)
  end

  # A scanner that stalls until its process group is terminated.
  def stalling_scanner(dir)
    <<~BASH
      printf '%s\\n' "secret-scan $*" >> "#{dir}/audit-invocations.log"
      trap 'printf "terminated\\n" > "#{dir}/secret-scan.terminated"; exit 143' TERM
      sleep 30
    BASH
  end

  def run_with_budget(dir, script_path, budget: "1")
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    stdout, stderr, status = Open3.capture3(
      env(dir).merge("SECURITY_AUDIT_MAX_ELAPSED_SECONDS" => budget),
      script_path,
      chdir: dir
    )
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

    [ stdout, stderr, status, elapsed ]
  end

  def wait_for_file(path, timeout: 10)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until File.exist?(path)
      raise "timed out waiting for #{path}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
  end

  def prepare_fixture(dir, codes: {}, scripts: {}, git: false)
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.mkdir_p(File.join(dir, "stubbin"))

    audit_path = File.join(dir, "bin", "audit")
    FileUtils.cp(File.expand_path("../../bin/audit", __dir__), audit_path)
    FileUtils.chmod("+x", audit_path)

    components.each do |name|
      write_executable(
        File.join(dir, "bin", name),
        scripts.fetch(name) { component_stub(dir, name, codes.fetch(name, [ 0 ])) }
      )
    end

    initialize_git_repository(dir) if git

    audit_path
  end

  def components
    %w[secret-scan brakeman bundler-audit yarn-audit-check]
  end

  def component_stub(dir, name, codes)
    File.write(File.join(dir, "codes-#{name}"), "#{codes.join("\n")}\n")
    <<~BASH
      #!/usr/bin/env bash
      printf '%s\\n' "#{name} $*" >> "#{dir}/audit-invocations.log"
      count_file="#{dir}/attempts-#{name}"
      count=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
      printf '%s' "$count" > "$count_file"
      codes_file="#{dir}/codes-#{name}"
      code=$(sed -n "${count}p" "$codes_file" 2>/dev/null)
      if [ -z "$code" ]; then
        code=$(tail -n 1 "$codes_file" 2>/dev/null || echo 0)
      fi
      exit "$code"
    BASH
  end

  def initialize_git_repository(dir)
    File.write(File.join(dir, "tracked.txt"), "original\n")
    system("git", "init", "--quiet", dir, out: File::NULL, err: File::NULL)
    system("git", "-C", dir, "add", "tracked.txt", out: File::NULL, err: File::NULL)
    system(
      "git", "-C", dir, "-c", "user.email=audit@example.com", "-c", "user.name=Audit",
      "commit", "--quiet", "-m", "initial", out: File::NULL, err: File::NULL
    )
  end

  def write_executable(path, contents)
    File.write(path, contents)
    FileUtils.chmod("+x", path)
  end
end
