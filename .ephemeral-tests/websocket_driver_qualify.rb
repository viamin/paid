# frozen_string_literal: true

require "bundler"
require "digest"
require "json"
require "open3"
require "fileutils"
require "tmpdir"
require "rbconfig"

root = File.expand_path("..", __dir__)
output = File.join(root, "tmp/test_prof")
FileUtils.mkdir_p(output)
receipt = File.join(output, "websocket-driver-qualification.json")
lockfile = File.join(root, "Gemfile.lock")

if ENV["PAID_WS_QUALIFIED"] == "1"
  proof = JSON.parse(File.read(receipt))
  raise "Qualified lockfile changed" unless Digest::SHA256.file(lockfile).hexdigest == proof.fetch("lockfile_sha256")

  require "websocket/driver"
  raise "Wrong ActionCable driver version" unless Gem.loaded_specs.fetch("websocket-driver").version.to_s == "0.9.2"
else
  original = File.binread(lockfile)
  expected = original.gsub("websocket-driver (0.9.1)", "websocket-driver (0.9.2)").sub(
    "8b6c5c0834f77f53b86d486cc761c99d60df807a8264267ea52fca0da660bb1e",
    "e209b7fc987347ece48aec8ef724f6281ae8d3c540bf018f2cfb84923339f576"
  )
  raise "Unexpected starting dependency" unless original.scan("websocket-driver (0.9.1)").length == 2

  bundler_version = Bundler::LockfileParser.new(original).bundler_version.to_s
  bundler = Gem.bin_path("bundler", "bundle", bundler_version)
  environment = Bundler.unbundled_env.merge(
    "GEM_PATH" => Gem.path.join(File::PATH_SEPARATOR), "GEM_HOME" => Gem.dir
  )
  run = lambda do |env, seconds, *command, **options|
    Open3.capture3(env, "timeout", "--signal=TERM", "--kill-after=5s", "#{seconds}s", *command, **options)
  end
  cases = File.join(__dir__, "websocket_driver_cases_spec.rb")

  reports = Dir.mktmpdir("websocket-security") do |directory|
    old_report = File.join(output, "websocket-driver-old.json")
    _, _, status = run.call(environment, 45, RbConfig.ruby, cases, "0.9.1", old_report, chdir: directory)
    raise "Old-version probe did not report its expected failures" unless status.exitstatus == 1

    old = JSON.parse(File.read(old_report))
    expected_failures = [
      "WebSocket::Driver Draft75 releases excess legacy frame buffering",
      "WebSocket::Driver Draft76 releases excess legacy frame buffering",
      "WebSocket::Driver Hybi closes oversized input while awaiting Close acknowledgement",
      "WebSocket::Driver Hybi does not deliver application data after sending Close"
    ]
    failed = old.fetch("examples").select { |example| example.fetch("status") == "failed" }
    raise "Unexpected old-version behavior" unless old.dig("summary", "example_count") == 7 &&
      failed.map { |example| example.fetch("full_description") }.sort == expected_failures.sort &&
      failed.all? { |example| example.dig("exception", "class") == "RSpec::Expectations::ExpectationNotMetError" }

    updating = environment.merge("BUNDLE_GEMFILE" => File.join(root, "Gemfile"), "BUNDLE_FROZEN" => "false",
      "BUNDLE_PATH" => ENV["BUNDLE_PATH"] || Bundler.settings[:path],
      "BUNDLE_WITHOUT" => Array(Bundler.settings[:without]).join(":"))
    _, _, status = run.call(updating, 180, RbConfig.ruby, bundler, "update", "websocket-driver",
      "--patch", "--strict", "--conservative", "--cooldown", "3", chdir: root)
    raise "Native Bundler update failed: #{status.exitstatus}" unless status.success?
    raise "Bundler changed unrelated pins" unless File.binread(lockfile) == expected

    fixed_report = File.join(output, "websocket-driver-fixed.json")
    _, _, status = run.call(environment, 45, RbConfig.ruby, cases, "0.9.2", fixed_report, chdir: directory)
    fixed = JSON.parse(File.read(fixed_report))
    raise "Fixed-version behavior failed" unless status.success? && fixed.dig("summary", "example_count") == 7 &&
      %w[failure_count pending_count errors_outside_of_examples_count].all? { |key| fixed.fetch("summary").fetch(key).zero? }

    audit = environment.merge("BUNDLE_GEMFILE" => File.join(root, "Gemfile"), "BUNDLE_FROZEN" => "true")
    _, _, status = run.call(audit, 120, RbConfig.ruby, bundler, "exec", "bundler-audit", "check", "--update", chdir: root)
    raise "Fresh dependency audit failed: #{status.exitstatus}" unless status.success?

    { old: old.fetch("summary"), fixed: fixed.fetch("summary"),
      old_expected_failures: expected_failures, native_cooldown_days: 3,
      unrelated_pins_unchanged: true, audit_passed: true,
      checksum: "e209b7fc987347ece48aec8ef724f6281ae8d3c540bf018f2cfb84923339f576",
      lockfile_sha256: Digest::SHA256.file(lockfile).hexdigest }
  end

  File.write(receipt, JSON.pretty_generate(reports))
  FileUtils.cp(lockfile, File.join(output, "websocket-driver-fixed.lock"))
  Bundler.with_unbundled_env do
    ENV["PAID_WS_QUALIFIED"] = "1"
    ENV["BUNDLE_GEMFILE"] = File.join(root, "Gemfile")
    ENV["BUNDLE_FROZEN"] = "true"
    exec(RbConfig.ruby, bundler, "exec", RbConfig.ruby, File.join(root, "bin/rspec"))
  end
end
