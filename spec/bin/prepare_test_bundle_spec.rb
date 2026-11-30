# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "fileutils"
require "open3"
require "rbconfig"

# This exercises cache files and a fake bundle CLI; native acceptance is separate.
# rubocop:disable RSpec/DescribeClass
RSpec.describe "CI test bundle preparation", :no_db do
  let(:directory) { Dir.mktmpdir("prepare-test-bundle-spec") }
  let(:root) { File.join(directory, "checkout") }
  let(:scratch) { File.join(directory, "runner-temp") }
  let(:cache) { File.join(root, "vendor/bundle") }
  let(:script) { File.expand_path("../../bin/prepare-test-bundle", __dir__) }

  before do
    FileUtils.mkdir_p([ cache, scratch, File.join(directory, "bin") ])
    File.write(File.join(root, "Gemfile"), "source 'https://rubygems.org'\n")
    FileUtils.mkdir_p(File.join(root, ".bundle"))
    File.write(File.join(root, ".bundle/config"), "---\nBUNDLE_PATH: vendor/bundle\n")
    File.write(File.join(root, "Gemfile.lock"), "frozen test lock\n")
    FileUtils.mkdir_p(File.join(cache, "extensions"))
    File.binwrite(File.join(cache, "extensions/native.so"), "cached native bytes\x00")
    FileUtils.mkdir_p(File.join(cache, "sdk/.git/objects/info"))
    File.write(File.join(cache, "sdk/.git/objects/info/alternates"), File.join(cache, "git-cache/objects") + "\n")
    File.symlink(File.join(cache, "extensions/native.so"), File.join(cache, "native.so"))
    system("git", "init", "--quiet", root, exception: true)
    File.write(File.join(directory, "bin/bundle"), <<~'SCRIPT')
      #!/usr/bin/env ruby
      require "json"
      File.open(ENV.fetch("BUNDLE_COMMAND_LOG"), "a") { |file| file.puts(JSON.generate(ARGV)) }
      exit 1 if ARGV.first == "exec" && ENV["FAIL_NATIVE_CHECK"] == "true"
    SCRIPT
    File.chmod(0o755, File.join(directory, "bin/bundle"))
  end

  after { FileUtils.remove_entry(directory) }

  def prepare(temp: scratch, native_failure: false)
    environment = ENV.keys.grep(/\ABUNDLE/).to_h { |key| [ key, nil ] }.merge(
      "RUNNER_TEMP" => temp, "PATH" => "#{File.join(directory, 'bin')}:#{ENV.fetch('PATH')}",
      "BUNDLE_COMMAND_LOG" => File.join(directory, "commands.jsonl"), "FAIL_NATIVE_CHECK" => native_failure.to_s,
      "RUBYOPT" => nil, "RUBYLIB" => nil)
    Open3.capture3(environment, RbConfig.ruby, script, chdir: root)
  end

  def relocated
    Dir.glob(File.join(scratch, "paid-test-bundle-*/bundle")).first
  end

  # @spec TEST-SUITE-045
  it "preserves cached extension bytes and repairs installation-local references without installing" do
    original_inode = File.stat(File.join(cache, "extensions/native.so")).ino
    _output, error, status = prepare

    expect(status.success?).to be(true), error
    expect(File.exist?(cache)).to be(false)
    expect(File.binread(File.join(relocated, "native.so"))).to eq("cached native bytes\x00")
    expect(File.stat(File.join(relocated, "extensions/native.so")).ino).to eq(original_inode)
    expect(File.read(File.join(relocated, "sdk/.git/objects/info/alternates"))).to eq(File.join(relocated, "git-cache/objects") + "\n")
    commands = File.readlines(File.join(directory, "commands.jsonl")).map { |line| JSON.parse(line) }
    expect(commands.map(&:first)).to include("check", "exec")
    expect(commands.map(&:first)).not_to include("install")
    expect(File.read(File.join(root, "Gemfile.lock"))).to eq("frozen test lock\n")
  end

  # @spec TEST-SUITE-045
  it "checks an existing external installation without relocating or installing" do
    external = File.join(directory, "existing-bundle")
    FileUtils.mv(cache, external)
    File.write(File.join(root, ".bundle/config"), "---\nBUNDLE_PATH: #{external}\n")
    _output, error, status = prepare

    expect(status.success?).to be(true), error
    expect(File.binread(File.join(external, "extensions/native.so"))).to eq("cached native bytes\x00")
    expect(relocated).to be_nil
    commands = File.readlines(File.join(directory, "commands.jsonl")).map { |line| JSON.parse(line) }
    expect(commands.map(&:first)).to eq(%w[check exec])
  end

  # @spec TEST-SUITE-045
  it "rejects checkout-local scratch before moving any cache files" do
    _output, _error, status = prepare(temp: root)

    expect(status.success?).to be(false)
    expect(File.binread(File.join(cache, "native.so"))).to eq("cached native bytes\x00")
  end

  # @spec TEST-SUITE-045
  it "preserves tracked vendored source instead of moving it as a cache" do
    system("git", "-C", root, "add", "vendor/bundle/extensions/native.so", exception: true)
    _output, _error, status = prepare

    expect(status.success?).to be(false)
    expect(File.binread(File.join(cache, "native.so"))).to eq("cached native bytes\x00")
  end

  # @spec TEST-SUITE-045
  it "fails before tests and retains installed bytes when the native load check fails" do
    _output, _error, status = prepare(native_failure: true)

    expect(status.success?).to be(false)
    expect(File.binread(File.join(relocated, "native.so"))).to eq("cached native bytes\x00")
  end
end
# rubocop:enable RSpec/DescribeClass
