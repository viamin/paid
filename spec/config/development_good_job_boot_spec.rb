# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "json"
require "timeout"
require "tmpdir"
require "active_support/logger"

# @spec RAILS-CONTROL-PLANE-042
RSpec.describe "development GoodJob boot" do # rubocop:disable RSpec/DescribeClass
  let(:root) { File.expand_path("../..", __dir__) }

  it "pins worker constants across reloader requests and bounds file logging" do
    expect(boot_profile(worker: true)).to include("reloading" => false, "eager_load" => true,
      "stable_job_class" => true, "log_file_size" => 20 * 1024 * 1024)
  end

  it "keeps web development reloading enabled" do
    expect(boot_profile(worker: false)).to include("reloading" => true, "eager_load" => false,
      "log_file_size" => 20 * 1024 * 1024)
  end

  it "recreates a writable log path after rotation and keeps one backup" do
    Dir.mktmpdir("development-log") do |dir|
      path = File.join(dir, "development.log")
      logger = ActiveSupport::Logger.new(path, 1, 128)
      4.times { logger.info("diagnostic " * 20) }
      logger.close

      expect(File).to exist(path)
      expect(File.read(path)).to include("diagnostic")
      expect(Dir.glob("#{path}*").size).to eq(2)
    ensure
      logger&.close
    end
  end

  def boot_profile(worker:)
    source = <<~RUBY
      require "json"
      root = ARGV.fetch(0)
      if ARGV.fetch(1) == "worker"
        prefix = File.read(File.join(root, "bin/jobs")).split('require_relative "../config/environment"').first
        eval(prefix, TOPLEVEL_BINDING, File.join(root, "bin/jobs"))
      end
      require File.join(root, "config/environment")
      job_class = GoodJob::Job
      Rails.application.reloader.reload! if ARGV.fetch(1) == "worker"
      puts "BOOT_PROFILE=" + JSON.generate(reloading: Rails.application.config.reloading_enabled?,
        eager_load: Rails.application.config.eager_load, stable_job_class: job_class.equal?(GoodJob::Job),
        log_file_size: Rails.application.config.log_file_size)
    RUBY
    database = ENV.fetch("PAID_TEST_DATABASE", "paid_test")
    env = { "RAILS_ENV" => "development", "GOOD_JOB_EXECUTION_MODE" => "external",
            "GOOD_JOB_BOOTSTRAP_ON_START" => "false", "PAID_GOOD_JOB_WORKER" => nil,
            "RAILS_TEST_KEY" => nil, "RAILS_MASTER_KEY" => nil,
            "PAID_DEVELOPMENT_DATABASE" => database, "PAID_DEVELOPMENT_CABLE_DATABASE" => database }
    stdout, stderr, status = Timeout.timeout(60) do
      Open3.capture3(env, RbConfig.ruby, "-e", source, root, worker ? "worker" : "web", chdir: root)
    end
    expect(status.success?).to be(true), stderr
    JSON.parse(stdout.lines.find { |line| line.start_with?("BOOT_PROFILE=") }.delete_prefix("BOOT_PROFILE="))
  end
end
