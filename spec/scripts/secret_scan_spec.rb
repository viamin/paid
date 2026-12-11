# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "../support/exec_tmpdir"

# @spec REPO-SECRET-SCAN-001, REPO-SECRET-SCAN-002, REPO-SECRET-SCAN-004
RSpec.describe "bin/secret-scan" do # rubocop:disable RSpec/DescribeClass
  include ExecTmpdir

  it "runs Gitleaks protect against staged changes" do
    # @spec REPO-SECRET-SCAN-001
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir)

      stdout, stderr, status = Open3.capture3(env(dir), script_path, "--staged", chdir: dir)

      expect(status.success?).to be(true), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
      expect(gitleaks_invocations(dir).first).to include(
        "protect --staged --redact --no-banner",
        "--report-format json",
        "--report-path"
      )
    end
  end

  it "runs Gitleaks against repository contents for audit mode" do
    # @spec REPO-SECRET-SCAN-002
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir)

      stdout, stderr, status = Open3.capture3(env(dir), script_path, "--repo", chdir: dir)

      expect(status.success?).to be(true), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
      expect(gitleaks_invocations(dir).first).to include(
        "dir --redact --no-banner",
        "--config #{dir}/.gitleaks.toml",
        "--gitleaks-ignore-path #{dir}/.gitleaksignore",
        "--report-format json",
        "--report-path"
      )
    end
  end

  it "reports a completed scan with findings as a finding rather than a scanner failure" do
    # @spec REPO-SECRET-SCAN-004
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, gitleaks_exit: 1, report: finding_report)

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, "--repo", chdir: dir)

      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("Gitleaks allowlist")
      expect(stderr).to include("aws-access-token")
      expect(stderr).not_to include("AKIAIOSFODNN7EXAMPLE")
    end
  end

  it "reports a scan that did not complete as an incomplete scan" do
    # @spec REPO-SECRET-SCAN-004
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, gitleaks_exit: 1, report: "[]")

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, "--repo", chdir: dir)

      expect(status.exitstatus).to eq(2)
      expect(stderr).to include("did not complete")
    end
  end

  it "reports a missing report as an unclassified failure instead of a clean scan" do
    # @spec REPO-SECRET-SCAN-004
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, gitleaks_exit: 1, report: nil)

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, "--repo", chdir: dir)

      expect(status.exitstatus).to eq(4)
      expect(stderr).not_to include("no secrets")
    end
  end

  it "reports a missing report as an unclassified failure when the scanner exits zero" do
    # @spec REPO-SECRET-SCAN-004
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, gitleaks_exit: 0, report: nil)

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, "--repo", chdir: dir)

      expect(status.exitstatus).to eq(4)
      expect(stderr).to include("did not produce a report")
    end
  end

  it "reports an unreadable report as an unclassified failure when the scanner exits zero" do
    # @spec REPO-SECRET-SCAN-004
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, gitleaks_exit: 0, report: "{\"findings\": true}")

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, "--repo", chdir: dir)

      expect(status.exitstatus).to eq(4)
      expect(stderr).to include("did not produce a report")
    end
  end

  it "reports findings from the report when the scanner exits zero" do
    # @spec REPO-SECRET-SCAN-004
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, gitleaks_exit: 0, report: finding_report)

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, "--repo", chdir: dir)

      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("aws-access-token")
      expect(stderr).not_to include("AKIAIOSFODNN7EXAMPLE")
    end
  end

  it "reports an unavailable scanner as a configuration error" do
    # @spec REPO-SECRET-SCAN-004
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir)
      environment = env(dir).merge("GITLEAKS_BIN" => File.join(dir, "bin", "missing-gitleaks"))

      _stdout, stderr, status = Open3.capture3(environment, script_path, "--repo", chdir: dir)

      expect(status.exitstatus).to eq(3)
      expect(stderr).to include("Gitleaks")
    end
  end

  it "reports a failed scanner installer as a configuration error without running the scanner" do
    # @spec REPO-SECRET-SCAN-004
    Dir.mktmpdir("secret-scan-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir)
      write_executable(File.join(dir, "bin", "install-gitleaks"), "#!/usr/bin/env bash\nexit 1\n")

      _stdout, stderr, status = Open3.capture3(env(dir).merge("GITLEAKS_BIN" => nil), script_path, "--repo", chdir: dir)

      expect(status.exitstatus).to eq(3)
      expect(stderr).to include("Gitleaks")
      expect(gitleaks_invocations(dir)).to be_empty
    end
  end

  def env(dir)
    { "PATH" => "#{File.join(dir, 'stubbin')}:#{ENV.fetch('PATH')}" }
  end

  def gitleaks_invocations(dir)
    path = File.join(dir, "gitleaks-invocations.log")
    return [] unless File.exist?(path)

    File.read(path).lines.map(&:chomp)
  end

  def finding_report
    JSON.generate([
      {
        "RuleID" => "aws-access-token",
        "Description" => "AWS Access Token",
        "StartLine" => 12,
        "File" => "app/tracked.rb",
        "Match" => "AKIAIOSFODNN7EXAMPLE",
        "Secret" => "REDACTED"
      }
    ])
  end

  def prepare_fixture(dir, gitleaks_exit: 0, report: "[]")
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.mkdir_p(File.join(dir, "stubbin"))
    FileUtils.cp(File.expand_path("../../bin/secret-scan", __dir__), File.join(dir, "bin", "secret-scan"))
    FileUtils.chmod("+x", File.join(dir, "bin", "secret-scan"))
    File.write(File.join(dir, ".gitleaks.toml"), "title = 'test'\n")
    File.write(File.join(dir, ".gitleaksignore"), "")
    FileUtils.mkdir_p(File.join(dir, "app"))
    File.write(File.join(dir, "app", "tracked.rb"), "puts 'tracked'\n")
    File.write(File.join(dir, "gitleaks-report.json"), report) if report

    write_executable(
      File.join(dir, "bin", "install-gitleaks"),
      <<~BASH
        #!/usr/bin/env bash
        printf '%s\\n' "#{dir}/bin/fake-gitleaks"
      BASH
    )

    write_executable(
      File.join(dir, "bin", "fake-gitleaks"),
      <<~BASH
        #!/usr/bin/env bash
        printf '%s\\n' "$*" >> "#{dir}/gitleaks-invocations.log"
        report_path=""
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --report-path) report_path="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -n "$report_path" ] && [ -f "#{dir}/gitleaks-report.json" ]; then
          cp "#{dir}/gitleaks-report.json" "$report_path"
        fi
        exit #{gitleaks_exit}
      BASH
    )

    write_executable(
      File.join(dir, "stubbin", "git"),
      <<~BASH
        #!/usr/bin/env bash
        if [[ "$1" == "ls-files" && "$2" == "-z" ]]; then
          printf 'app/tracked.rb\\0'
          exit 0
        fi

        echo "unexpected git command: $*" >&2
        exit 1
      BASH
    )

    File.join(dir, "bin", "secret-scan")
  end

  def write_executable(path, contents)
    File.write(path, contents)
    FileUtils.chmod("+x", path)
  end
end
