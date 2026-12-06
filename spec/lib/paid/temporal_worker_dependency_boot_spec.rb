# frozen_string_literal: true

require "spec_helper"
require "bundler"
require "open3"
require "rbconfig"

RSpec.describe "Temporal worker dependency boot" do # rubocop:disable RSpec/DescribeClass
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:worker) { File.join(root, "bin/temporal_worker") }

  # @spec TEMPORAL-ORCHESTRATION-024
  it "activates the locked dependencies before readiness helpers load JSON" do
    source = <<~RUBY
      worker = #{worker.inspect}
      prefix = File.read(worker, encoding: "UTF-8").split("\nrequire_relative \\\"../config/environment\\\"", 2).first
      eval(prefix, TOPLEVEL_BINDING, worker)
      require "bundler/setup"
      puts JSON::VERSION
    RUBY
    env = worker_boot_environment(root).merge("LC_ALL" => "C", "LANG" => "C")
    stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-e", source, unsetenv_others: true)

    expect(status.success?).to be(true), stderr
    expect(stdout).to match(/\A2\./)
  end

  # @spec TEMPORAL-ORCHESTRATION-024
  it "preserves configured prepared bundle paths in the worker subprocess" do
    configured = { "BUNDLE_PATH" => "/configured/prepared/bundle",
      "BUNDLE_APP_CONFIG" => "/configured/prepared/config", "BUNDLE_FROZEN" => "true" }
    stub_const("ENV", ENV.to_h.merge(configured))
    script = 'puts %w[BUNDLE_PATH BUNDLE_APP_CONFIG BUNDLE_FROZEN].map { |key| ENV.fetch(key) }'
    stdout, stderr, status = Open3.capture3(worker_boot_environment(Dir.pwd),
      RbConfig.ruby, "-e", script, unsetenv_others: true)

    expect(status.success?).to be(true), stderr
    expect(stdout.lines.map(&:chomp)).to eq(configured.values)
  end

  # @spec TEMPORAL-ORCHESTRATION-024
  it "keeps the trusted measurement registry available after pre-Rails boot" do
    source = <<~RUBY
      require "bundler/setup"
      require "zeitwerk"
      worker = #{worker.inspect}
      boot = File.readlines(worker, encoding: "UTF-8").take_while { |line| !line.include?("../config/environment") }
      registry_boot = boot.select { |line| line.start_with?("require_relative") && line.include?("trusted_measurements") }.join
      eval(registry_boot, TOPLEVEL_BINDING, worker)
      loader = Zeitwerk::Loader.new
      loader.push_dir(#{File.join(root, "app/services").inspect})
      loader.setup
      begin
        TrustedMeasurements.check_class("unregistered_worker_boot_probe")
      rescue TrustedMeasurements::UnknownCheckError
        puts "unregistered measurement rejected"
      end
    RUBY
    stdout, stderr, status = Open3.capture3(worker_boot_environment(root), RbConfig.ruby, "-e", source,
      unsetenv_others: true)

    expect(status.success?).to be(true), stderr
    expect(stdout.strip).to eq("unregistered measurement rejected")
  end

  def worker_boot_environment(root)
    environment = Bundler.unbundled_env.merge("BUNDLE_GEMFILE" => File.join(root, "Gemfile"), "RAILS_ENV" => "test")
    %w[BUNDLE_PATH BUNDLE_APP_CONFIG BUNDLE_FROZEN].each do |key|
      environment[key] = ENV[key] if ENV.key?(key)
    end
    environment
  end
end
