# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"
require "yaml"
require_relative "../support/exec_tmpdir"

# @spec REPO-DEPENDENCY-AUDIT-010
RSpec.describe "bin/bundler-audit" do # rubocop:disable RSpec/DescribeClass
  include ExecTmpdir

  it "reports a clean audit as passed" do
    Dir.mktmpdir("bundler-audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir)

      stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(0), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
      expect(stdout).to include("No vulnerabilities found")
    end
  end

  it "reports a vulnerable gem as completed findings" do
    Dir.mktmpdir("bundler-audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, advisory: true)

      stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(1), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
      expect(stdout).to include("GHSA-demo-demo-demo")
    end
  end

  it "reports a missing Gemfile.lock as a configuration error" do
    Dir.mktmpdir("bundler-audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, gemfile_lock: false)

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(3)
      expect(stderr).to include("Gemfile.lock")
    end
  end

  # @spec REPO-DEPENDENCY-AUDIT-016
  it "reports an unusable ignore-file configuration as a configuration error" do
    Dir.mktmpdir("bundler-audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, ignore_config: "ignore: GHSA-demo-demo-demo\n")

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(3)
      expect(stderr).to include("configuration is invalid")
    end
  end

  # @spec REPO-DEPENDENCY-AUDIT-017
  it "cites a tracking issue for every ignored advisory" do
    path = File.expand_path("../../config/bundler-audit.yml", __dir__)
    lines = File.read(path).lines
    entries = lines.each_with_index.select { |line, _index| line.match?(/^\s+- (GHSA|CVE)-/) }

    expect(entries.map { |line, _index| line.strip.delete_prefix("- ") }).to eq(YAML.safe_load_file(path).fetch("ignore"))

    entries.each do |line, index|
      expect(rationale_above(lines, index)).to match(/tracked by #\d+/i),
                                                "#{line.strip} must cite a tracking issue"
    end
  end

  it "reports an audit that exits zero without a report as an incomplete scan" do
    Dir.mktmpdir("bundler-audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, cli: :silent_zero_exit)
      environment = env(dir).merge("RUBYOPT" => "-I#{File.join(dir, 'cli-stub')}")

      _stdout, _stderr, status = Open3.capture3(environment, script_path, chdir: dir)

      expect(status.exitstatus).to eq(2)
    end
  end

  it "reports an advisory database download failure as an incomplete scan" do
    Dir.mktmpdir("bundler-audit-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, cli: :download_failed)
      environment = env(dir).merge("RUBYOPT" => "-I#{File.join(dir, 'cli-stub')}")

      _stdout, stderr, status = Open3.capture3(environment, script_path, chdir: dir)

      expect(status.exitstatus).to eq(2)
      expect(stderr).to include("did not complete")
    end
  end

  def env(dir)
    {
      "PATH" => "#{File.join(dir, 'stubbin')}:#{ENV.fetch('PATH')}",
      "BUNDLE_GEMFILE" => File.expand_path("../../Gemfile", __dir__),
      "BUNDLER_AUDIT_DB" => File.join(dir, "advisory-db")
    }
  end

  def prepare_fixture(dir, advisory: false, gemfile_lock: true, cli: nil, ignore_config: "ignore: []\n")
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.mkdir_p(File.join(dir, "config"))
    FileUtils.mkdir_p(File.join(dir, "advisory-db", "gems"))
    FileUtils.cp(File.expand_path("../../bin/bundler-audit", __dir__), File.join(dir, "bin", "bundler-audit"))
    FileUtils.chmod("+x", File.join(dir, "bin", "bundler-audit"))
    File.write(File.join(dir, "config", "bundler-audit.yml"), ignore_config)

    if gemfile_lock
      File.write(File.join(dir, "Gemfile.lock"), <<~LOCK)
        GEM
          remote: https://rubygems.org/
          specs:
            demo-pkg (1.0.0)

        PLATFORMS
          ruby

        DEPENDENCIES
          demo-pkg
      LOCK
    end

    if advisory
      FileUtils.mkdir_p(File.join(dir, "advisory-db", "gems", "demo-pkg"))
      File.write(File.join(dir, "advisory-db", "gems", "demo-pkg", "GHSA-demo-demo-demo.yml"), <<~YAML)
        title: Demo advisory
        date: 2026-01-01
        description: A demo advisory used by the bundler-audit spec.
        patched_versions:
          - ">= 2.0.0"
        unaffected_versions: []
        cve: "2026-0001"
        ghsa: "demo-demo-demo"
        url: https://example.test/advisories/GHSA-demo-demo-demo
      YAML
    end

    write_cli_stub(dir, cli) if cli

    File.join(dir, "bin", "bundler-audit")
  end

  def write_cli_stub(dir, outcome)
    cli_dir = File.join(dir, "cli-stub", "bundler", "audit")
    FileUtils.mkdir_p(cli_dir)
    File.write(File.join(cli_dir, "cli.rb"), <<~RUBY)
      require "bundler/audit/configuration"

      module Bundler
        module Audit
          class Database
            class DownloadFailed < RuntimeError; end
          end

          class CLI
            def self.start(*)
              #{cli_stub_outcome(outcome)}
            end
          end
        end
      end
    RUBY
  end

  def cli_stub_outcome(outcome)
    return "exit 0" if outcome == :silent_zero_exit

    'raise Database::DownloadFailed, "advisory database download failed"'
  end

  # The comment block that documents an ignored advisory sits directly above
  # its list entry, so the rationale is read from the lines before it.
  def rationale_above(lines, index)
    block = []
    cursor = index - 1
    while cursor >= 0 && lines[cursor].strip.start_with?("#")
      block.unshift(lines[cursor])
      cursor -= 1
    end
    block.join
  end
end
