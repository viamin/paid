# frozen_string_literal: true

require "rails_helper"
require "digest"
require "fileutils"
require "open3"
require "time"

RSpec.describe "Excon dependency qualification" do
  def native_command(*command, env: {})
    stdout, stderr, status = Bundler.with_unbundled_env do
      Open3.capture3({ "BUNDLE_FROZEN" => "true" }.merge(env),
        "/usr/bin/timeout", "--kill-after=5s", "240s", *command, chdir: Rails.root)
    end
    raise "Native #{command.first(3).join(' ')} failed (#{status.exitstatus}): #{stderr.last(2000)} #{stdout.last(2000)}" unless status.success?

    stdout
  end

  def native_controls
    <<~'RUBY'
      require "json"
      require "docker"
      version = Gem.loaded_specs.fetch("excon").version.to_s
      raise "Unexpected Excon version" unless version == ARGV.fetch(0)
      connection = Docker::Connection.new("http://dependency-control.invalid", mock: true)
      Excon.stub({ method: :get, path: "/_ping" }, status: 200, body: "OK")
      raise "Ping compatibility failed" unless connection.ping == "OK"
      Excon.stub({ method: :get, path: "/version" }, status: 200, body: JSON.generate("ApiVersion" => "1.47"))
      raise "JSON compatibility failed" unless connection.version.fetch("ApiVersion") == "1.47"
      Excon.stub({ method: :post, path: "/containers/create" }, status: 201, body: JSON.generate("Id" => "local-control"))
      created = connection.post("/containers/create", {}, body: JSON.generate("Image" => "local-control"))
      raise "POST compatibility failed" unless JSON.parse(created).fetch("Id") == "local-control"
      Excon.stub({ method: :get, path: "/missing" }, status: 404, body: "local missing resource")
      begin
        connection.get("/missing")
        raise "Missing error translation"
      rescue Docker::Error::NotFoundError
      end
      puts JSON.generate(version: version, compatibility_controls: 4, external_network_requests: 0)
    RUBY
  end

  it "resolves a cooled native lock update and preserves Docker API behavior" do # @spec TOOLCHAIN-PIN-050 TOOLCHAIN-PIN-052
    lock = Rails.root.join("Gemfile.lock")
    original = lock.binread
    output = Rails.root.join("tmp/test_prof/excon-6236")
    FileUtils.mkdir_p(output)
    control = output.join("native_controls.rb")
    control.write(native_controls)
    baseline = JSON.parse(native_command("bundle", "exec", "ruby", control.to_s, "1.8.0"))
    native_command("bundle", "update", "excon", "--conservative",
      env: { "BUNDLE_FROZEN" => "false", "BUNDLE_COOLDOWN" => "3", "BUNDLE_JOBS" => "2" })
    candidate = lock.binread
    metadata = native_command("curl", "--fail", "--silent", "--show-error", "--connect-timeout", "10", "--max-time", "30",
      "https://rubygems.org/api/v1/versions/excon.json")
    release = JSON.parse(metadata).find { |row| row.fetch("number") == "1.13.0" }
    expect(Time.current.utc - Time.iso8601(release.fetch("created_at"))).to be >= 72.hours
    expect(Gem::Requirement.new(release.fetch("ruby_version"))).to be_satisfied_by(Gem::Version.new(RUBY_VERSION))
    old_spec = original.lines.find { |line| line.start_with?("    excon (") }
    old_checksum = original.lines.find { |line| line.start_with?("  excon (") }
    new_spec = "    excon (1.13.0)\n"
    new_checksum = "  excon (1.13.0) sha256=#{release.fetch('sha')}\n"
    expect(candidate).to include(new_spec, new_checksum)
    package = JSON.parse(native_command("curl", "--fail", "--silent", "--show-error", "--connect-timeout", "10", "--max-time", "30",
      "https://rubygems.org/api/v2/rubygems/excon/versions/1.13.0.json"))
    expect(package.fetch("dependencies").fetch("runtime")).to be_empty
    expect(original).to include("#{old_spec}      logger\n")
    expect(candidate.sub(new_spec, "#{old_spec}      logger\n").sub(new_checksum, old_checksum)).to eq(original)
    native_command("bundle", "check")
    fixed = JSON.parse(native_command("bundle", "exec", "ruby", control.to_s, "1.13.0"))
    audit = native_command("bundle", "exec", "bundler-audit", "check", "--update")
    expect(audit).to include("No vulnerabilities found")
    backend_files = %w[
      spec/services/containers/backends/local_docker_spec.rb
      spec/services/containers/backends/local_docker_transport_spec.rb
      spec/services/execution_runners/local_docker_runner_spec.rb
    ]
    backend_report = output.join("backend-report.json")
    native_command("bundle", "exec", "rspec", "--options", "/dev/null", "--seed", "6236",
      "--format", "json", "--out", backend_report.to_s, *backend_files)
    report = JSON.parse(backend_report.read)
    expect(report.fetch("summary").values_at("failure_count", "pending_count", "errors_outside_of_examples_count")).to eq([ 0, 0, 0 ])
    shared_examples = %w[
      spec/support/shared_examples/docker_transport_deadline.rb
      spec/support/shared_examples/execution_runner_contract.rb
      spec/support/shared_examples/no_shared_filesystem_conformance.rb
      spec/support/shared_examples/secure_execution_runner_contract.rb
    ]
    reported_files = report.fetch("examples").map { |example| example.fetch("file_path").delete_prefix("./") }.uniq
    expect(reported_files.sort).to eq((backend_files + shared_examples).sort)
    output.join("candidate.lock").binwrite(candidate)
    output.join("qualification.json").write(JSON.pretty_generate(
      baseline: baseline, fixed: fixed, release: release.slice("number", "created_at", "sha", "ruby_version"),
      original_sha256: Digest::SHA256.hexdigest(original), candidate_sha256: Digest::SHA256.hexdigest(candidate),
      unrelated_pins_preserved: true, upgraded_package_metadata: "Excon no longer declares logger",
      native_cooldown_days: 3, frozen_check_passed: true, audit_passed: true,
      backend_files: backend_files, backend_summary: report.fetch("summary")
    ))
  ensure
    lock.binwrite(original) if lock && original
  end
end
