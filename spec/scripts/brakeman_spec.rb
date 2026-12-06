# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../support/exec_tmpdir"

# @spec REPO-DEPENDENCY-AUDIT-010
RSpec.describe "bin/brakeman" do # rubocop:disable RSpec/DescribeClass
  include ExecTmpdir

  it "runs Brakeman with the audit flags and reports a clean analysis as passed" do
    Dir.mktmpdir("brakeman-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, brakeman_exit: 0)

      stdout, stderr, status = Open3.capture3(env(dir), script_path, "--quiet", "--exit-on-warn", chdir: dir)

      expect(status.exitstatus).to eq(0), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
      expect(File.read(File.join(dir, "brakeman-invocations.log")).lines.map(&:chomp)).to eq([
        "--ensure-latest --quiet --exit-on-warn"
      ])
    end
  end

  it "reports Brakeman warnings as completed findings" do
    Dir.mktmpdir("brakeman-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, brakeman_exit: 3)

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("findings")
    end
  end

  it "reports an outdated Brakeman as a configuration error" do
    Dir.mktmpdir("brakeman-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, brakeman_exit: 5)

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(3)
      expect(stderr).to include("configuration")
    end
  end

  it "reports an unexpected Brakeman status as an unclassified failure" do
    Dir.mktmpdir("brakeman-spec", exec_tmpdir) do |dir|
      script_path = prepare_fixture(dir, brakeman_exit: 1)

      _stdout, stderr, status = Open3.capture3(env(dir), script_path, chdir: dir)

      expect(status.exitstatus).to eq(4)
      expect(stderr).to include("1")
    end
  end

  def env(dir)
    {
      "PATH" => "#{File.join(dir, 'stubbin')}:#{ENV.fetch('PATH')}",
      "BRAKEMAN_BIN" => File.join(dir, "bin", "fake-brakeman")
    }
  end

  def prepare_fixture(dir, brakeman_exit:)
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.mkdir_p(File.join(dir, "stubbin"))
    FileUtils.cp(File.expand_path("../../bin/brakeman", __dir__), File.join(dir, "bin", "brakeman"))
    FileUtils.chmod("+x", File.join(dir, "bin", "brakeman"))

    write_executable(
      File.join(dir, "bin", "fake-brakeman"),
      <<~BASH
        #!/usr/bin/env bash
        printf '%s\\n' "$*" >> "#{dir}/brakeman-invocations.log"
        exit #{brakeman_exit}
      BASH
    )

    File.join(dir, "bin", "brakeman")
  end

  def write_executable(path, contents)
    File.write(path, contents)
    FileUtils.chmod("+x", path)
  end
end
