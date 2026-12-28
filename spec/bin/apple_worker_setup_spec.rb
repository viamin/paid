# frozen_string_literal: true

require "rails_helper"
require "fileutils"
require "open3"
require "tmpdir"

# @spec APPLE-SETUP-007
RSpec.describe "bin/apple-worker-setup" do # rubocop:disable RSpec/DescribeClass
  let(:script_path) { File.expand_path("../../bin/apple-worker-setup", __dir__) }
  let(:readiness_response) do
    {
      "cpu" => { "available_cores" => 4 },
      "memory" => { "free_percent" => 50 },
      "disk" => { "free_gib" => 200 },
      "network" => { "proxy_relay" => "paid-egress" }
    }
  end

  describe "CLI parsing and exit codes" do
    # @spec APPLE-SETUP-009
    it "lists the deployment declaration as a preflight option" do
      stdout, stderr, status = run_setup("--help")
      expect(status.exitstatus).to eq(0), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
      expect(stderr).to include("RAILS_BOOTED=false")
      usage = [ stdout, stderr ].join("\n")
      expect(usage).to include("Usage:", "--preflight", "--smoke")
      expect(usage.index("--deployment-declaration")).to be < usage.index("Smoke options")
    end

    # @spec APPLE-SETUP-010
    it "rejects a deployment declaration outside the checkout" do
      _stdout, stderr, status = run_setup("--preflight", "--deployment-declaration", "../outside.json")

      expect(status.exitstatus).to eq(2), -> { "stderr: #{stderr}" }
      expect(stderr).to include("--deployment-declaration must name a JSON file inside this checkout.")
    end

    # @spec APPLE-SETUP-010
    it "rejects a declaration symlinked from outside the checkout" do
      Dir.mktmpdir("outside-deployment-declaration") do |dir|
        outside_path = File.join(dir, "declaration.json")
        File.write(outside_path, deployment_declaration.to_json)
        with_deployment_symlink(outside_path) do |path|
          _stdout, stderr, status = run_setup("--preflight", "--deployment-declaration", path)

          expect(status.exitstatus).to eq(2), -> { "stderr: #{stderr}" }
          expect(stderr).to include("--deployment-declaration must name a JSON file inside this checkout.")
        end
      end
    end

    # @spec APPLE-SETUP-010
    it "rejects an unparseable deployment declaration" do
      with_deployment_file("not json") do |path|
        _stdout, stderr, status = run_setup("--preflight", "--deployment-declaration", path)

        expect(status.exitstatus).to eq(2), -> { "stderr: #{stderr}" }
        expect(stderr).to include("Invalid deployment declaration")
      end
    end

    # @spec APPLE-SETUP-010
    it "rejects a schema-invalid deployment declaration" do
      invalid_declaration = deployment_declaration.merge(
        "secret_references" => { "host_service_token" => "literal-token", "guest_executor_token" => "secret://paid/guest" }
      )
      with_deployment_file(invalid_declaration.to_json) do |path|
        _stdout, stderr, status = run_setup("--preflight", "--deployment-declaration", path)

        expect(status.exitstatus).to eq(2), -> { "stderr: #{stderr}" }
        expect(stderr).to include("Invalid deployment declaration")
      end
    end

    # @spec APPLE-SETUP-010
    it "rejects a deployment declaration the operator cannot read" do
      skip "root bypasses file permissions" if Process.uid.zero?

      with_deployment_file(deployment_declaration.to_json, mode: 0o000) do |path|
        _stdout, stderr, status = run_setup("--preflight", "--deployment-declaration", path)

        expect(status.exitstatus).to eq(2), -> { "stderr: #{stderr}" }
        expect(stderr).to include("Invalid deployment declaration")
      end
    end

    # @spec APPLE-SETUP-010
    it "passes a valid deployment declaration to preflight" do
      with_deployment_file(deployment_declaration.to_json) do |path|
        stdout, _stderr, status = run_setup(
          "--preflight", "--image", deployment_declaration.fetch("image_digest"), "--deployment-declaration", path
        )

        expect(status.exitstatus).to eq(1), -> { "stdout: #{stdout}" }
        expect(stdout).to include("host service did not return deployment readiness")
        expect(stdout).not_to include("no reviewed deployment declaration")
      end
    end

    it "exits 2 when --smoke is used without --project or --image" do
      _stdout, stderr, status = run_setup("--smoke", env: { "APPLE_VERIFICATION_HOST_URL" => "https://macos-worker.example.test/lifecycle", "APPLE_VERIFICATION_HOST_TOKEN" => "host-token" })
      expect(status.exitstatus).to eq(2), -> { "stderr: #{stderr}" }
      expect(stderr).to include("RAILS_BOOTED=false")
      expect(stderr).to include("--project and --image")
    end

    it "exits 2 with usage when --smoke is missing APPLE_VERIFICATION_HOST_URL or HOST_TOKEN" do
      _stdout, stderr, status = run_setup("--smoke", "--project", "1", "--image", "sha256:abc")
      expect(status.exitstatus).to eq(2), -> { "stderr: #{stderr}" }
      expect(stderr).to include("RAILS_BOOTED=false")
      expect(stderr).to include("--smoke requires APPLE_VERIFICATION_HOST_URL")
      expect(stderr).to include("Usage:")
    end

    # @spec TEST-SUITE-008
    it "uses Rails database settings when DATABASE_URL is absent" do
      stdout, stderr, status = run_setup("--preflight", env: { "DATABASE_URL" => nil })
      expect([ 0, 1 ]).to include(status.exitstatus), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
      expect(stdout).to include("# Apple worker setup report")
    end

    it "exits 0 or 1 in preflight mode and prints a Markdown report" do
      stdout, _stderr, status = run_setup("--preflight")
      # Preflight on a non-macOS test host will surface gaps (no Tart,
      # no Xcode, no host service), so exit 1 is expected; the test only
      # asserts that the driver runs to completion and prints Markdown.
      expect([ 0, 1 ]).to include(status.exitstatus), -> { stdout }
      expect(stdout).to include("# Apple worker setup report")
      expect(stdout).to include("## Preflight")
    end
  end

  def run_setup(*args, env: {})
    base_env = {
      "BUNDLE_GEMFILE" => File.expand_path("../../Gemfile", __dir__),
      # @spec TEST-SUITE-008
      # Open3 inherits DB_* settings; a URL is optional in Rails config.
      "PAID_SKIP_DATABASE_RUNTIME_ROLE_GUARD" => "true",
      "APPLE_VERIFICATION_HOST_URL" => "",
      "APPLE_VERIFICATION_HOST_TOKEN" => ""
    }

    Dir.mktmpdir("apple-worker-setup-spec") do |dir|
      # @spec TEST-SUITE-010
      probe = File.join(dir, "boot_probe.rb")
      File.write(probe, 'at_exit { warn "RAILS_BOOTED=#{defined?(Rails::Application) ? true : false}" }')
      base_env["RUBYOPT"] = [ ENV["RUBYOPT"], "-r#{probe}" ].compact.join(" ")
      base_env["HOME"] = dir
      Open3.capture3(base_env.merge(env), script_path, *args, chdir: dir)
    end
  end

  def with_deployment_file(contents, mode: nil)
    path = Rails.root.join("tmp", "apple-worker-setup-#{SecureRandom.hex}.json")
    File.write(path, contents)
    File.chmod(mode, path) if mode
    yield path.relative_path_from(Rails.root).to_s
  ensure
    FileUtils.rm_f(path) if path
  end

  def with_deployment_symlink(target)
    path = Rails.root.join("tmp", "apple-worker-setup-#{SecureRandom.hex}.json")
    File.symlink(target, path)
    yield path.relative_path_from(Rails.root).to_s
  ensure
    FileUtils.rm_f(path) if path
  end

  def deployment_declaration
    {
      "version" => 1, "service_identity" => "paid-apple-worker", "image_digest" => "sha256:#{'a' * 64}",
      "guest_executor" => { "endpoint" => "https://guest-executor.internal/v1", "version" => "2026.12.0", "protocol_version" => 1 },
      "secret_references" => { "host_service_token" => "secret://paid/host", "guest_executor_token" => "secret://paid/guest" },
      "storage_root" => "/var/lib/paid/apple-worker", "capacity" => { "cpu_cores" => 4, "memory_mib" => 8192, "max_active_vms" => 1 },
      "network" => { "proxy_relay" => "paid-egress" }
    }
  end
end
