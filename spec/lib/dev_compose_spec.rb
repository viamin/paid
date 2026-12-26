# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "digest"
require "json"
require "open3"
require "tmpdir"

module DevCompose
end

RSpec.describe DevCompose do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:script_path) { File.join(root, "bin/dev-compose") }

  # Stubs "docker" on PATH and captures every invocation's argv so a spec can
  # assert both whether docker was called and with which arguments, without a
  # real Docker daemon.
  def stub_docker(dir)
    calls_path = File.join(dir, "calls.jsonl")
    docker_stub = File.join(dir, "docker")
    File.write(docker_stub, <<~RUBY)
      #!/usr/bin/env ruby
      require "json"
      File.open(#{calls_path.inspect}, "a") { |f| f.puts(JSON.generate(ARGV)) }
    RUBY
    FileUtils.chmod(0o755, docker_stub)
    [ docker_stub, calls_path ]
  end

  def run_dev_compose(env, *args)
    Open3.capture3(env, script_path, *args)
  end

  def temporary_checkout(dir, project_name)
    checkout = File.join(dir, "checkout")
    FileUtils.mkdir_p(File.join(checkout, "bin"))
    FileUtils.cp(script_path, File.join(checkout, "bin/dev-compose"))
    File.write(File.join(checkout, ".env"), "COMPOSE_PROJECT_NAME=#{project_name}\n")
    checkout
  end

  def without_bundler_environment
    bundle_environment = ENV.keys.grep(/\ABUNDLE_/).to_h { |key| [ key, nil ] }
    ruby_options = ENV.fetch("RUBYOPT", "").split.reject { |option| option == "-rbundler/setup" }.join(" ")

    bundle_environment.merge("RUBYOPT" => ruby_options)
  end

  # @spec CONTAINER-RUNTIME-072
  it "starts Compose without the application bundle installed" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      checkout = temporary_checkout(dir, "paid-feature-branch")
      _docker_stub, calls_path = stub_docker(dir)
      env = without_bundler_environment.merge(
        "PATH" => "#{dir}:#{ENV.fetch('PATH')}",
        "COMPOSE_PROJECT_NAME" => nil
      )

      _stdout, stderr, status = Open3.capture3(env, File.join(checkout, "bin/dev-compose"), "ps", chdir: checkout)

      expect(status.success?).to be(true), -> { "stderr: #{stderr}" }
      expect(File.exist?(calls_path)).to be(true)
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "rejects the operating devcontainer's reserved project name from COMPOSE_PROJECT_NAME before calling docker" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "COMPOSE_PROJECT_NAME" => "paid" }

      _stdout, stderr, status = run_dev_compose(env, "ps")

      expect(status.success?).to be(false)
      expect(stderr).to include('refusing Compose project name "paid"')
      expect(File.exist?(calls_path)).to be(false)
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "rejects the operating devcontainer's reserved project name from the project .env before calling docker" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      checkout = temporary_checkout(dir, "paid")
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "COMPOSE_PROJECT_NAME" => nil }

      _stdout, stderr, status = Open3.capture3(env, File.join(checkout, "bin/dev-compose"), "ps")

      expect(status.success?).to be(false)
      expect(stderr).to include('refusing Compose project name "paid"')
      expect(File.exist?(calls_path)).to be(false)
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "rejects the operating devcontainer's reserved project name from a selected env file before calling docker" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      checkout = temporary_checkout(dir, "paid-feature-branch")
      env_file = File.join(dir, "compose.env")
      File.write(env_file, "COMPOSE_PROJECT_NAME=paid\n")
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "COMPOSE_PROJECT_NAME" => nil }

      _stdout, stderr, status = Open3.capture3(env, File.join(checkout, "bin/dev-compose"), "--env-file", env_file, "ps")

      expect(status.success?).to be(false)
      expect(stderr).to include('refusing Compose project name "paid"')
      expect(File.exist?(calls_path)).to be(false)
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "rejects an explicit -p paid argument before calling docker" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}" }

      _stdout, stderr, status = run_dev_compose(env, "-p", "paid", "up")

      expect(status.success?).to be(false)
      expect(stderr).to include('refusing Compose project name "paid"')
      expect(File.exist?(calls_path)).to be(false)
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "rejects an explicit attached -ppaid argument before calling docker" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}" }

      _stdout, stderr, status = run_dev_compose(env, "-ppaid", "up", "--build")

      expect(status.success?).to be(false)
      expect(stderr).to include('refusing Compose project name "paid"')
      expect(File.exist?(calls_path)).to be(false)
    end
  end

  # @spec CONTAINER-RUNTIME-072
  [
    [ "--project-name", "paid-dev-compose", "--project-name", "paid" ],
    [ "-p", "paid-dev-compose", "-p", "paid" ],
    [ "--project-name=paid-dev-compose", "-p", "paid" ]
  ].each do |arguments|
    it "rejects the last duplicated project-name flag before calling docker" do
      Dir.mktmpdir("dev-compose-spec") do |dir|
        _docker_stub, calls_path = stub_docker(dir)
        env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}" }

        _stdout, stderr, status = run_dev_compose(env, *arguments, "up")

        expect(status.success?).to be(false)
        expect(stderr).to include('refusing Compose project name "paid"')
        expect(File.exist?(calls_path)).to be(false)
      end
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "rejects the operating devcontainer's implicit build-image name as a project name" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "COMPOSE_PROJECT_NAME" => "paid-rails-app" }

      _stdout, _stderr, status = run_dev_compose(env, "ps")

      expect(status.success?).to be(false)
      expect(File.exist?(calls_path)).to be(false)
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "defaults to a checkout-scoped project name distinct from the operating devcontainer" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "COMPOSE_PROJECT_NAME" => nil }

      _stdout, stderr, status = run_dev_compose(env, "ps")

      expect(status.success?).to be(true), -> { "stderr: #{stderr}" }
      calls = File.readlines(calls_path).map { |line| JSON.parse(line) }
      expect(calls.length).to eq(1)
      expect(calls.first.first(2)).to eq(%w[compose --project-name])
      expect(calls.first[2]).to eq("paid-dev-compose-#{Digest::SHA256.hexdigest(root)[0, 12]}")
      expect(calls.first[2]).not_to eq("paid")
      expect(calls.first).to include("--project-directory", root, "-f", File.join(root, "docker-compose.yml"), "ps")
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "uses independent default project names for separate checkouts" do
    Dir.mktmpdir("dev-compose-checkouts") do |dir|
      checkout_paths = %w[first second].map do |name|
        checkout = File.join(dir, name)
        FileUtils.mkdir_p(File.join(checkout, "bin"))
        FileUtils.cp(script_path, File.join(checkout, "bin/dev-compose"))
        checkout
      end
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "COMPOSE_PROJECT_NAME" => nil }

      checkout_paths.each do |checkout|
        _stdout, stderr, status = Open3.capture3(env, File.join(checkout, "bin/dev-compose"), "ps")
        expect(status.success?).to be(true), -> { "stderr: #{stderr}" }
      end

      project_names = File.readlines(calls_path).map { |line| JSON.parse(line)[2] }
      expect(project_names).to eq(checkout_paths.map { |checkout| "paid-dev-compose-#{Digest::SHA256.hexdigest(checkout)[0, 12]}" })
      expect(project_names.uniq.length).to eq(checkout_paths.length)
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "keeps the isolated default when an exec command argument uses -p" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "COMPOSE_PROJECT_NAME" => nil }

      _stdout, stderr, status = run_dev_compose(env, "exec", "web", "git", "-p", "diff")

      expect(status.success?).to be(true), -> { "stderr: #{stderr}" }
      calls = File.readlines(calls_path).map { |line| JSON.parse(line) }
      expect(calls.first).to eq(
        %w[compose --project-name] + [ "paid-dev-compose-#{Digest::SHA256.hexdigest(root)[0, 12]}" ] +
          %w[--project-directory] + [ root ] +
          %w[-f] + [ File.join(root, "docker-compose.yml") ] +
          %w[exec web git -p diff]
      )
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "honors an explicit non-reserved project name without duplicating the flag" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}" }

      _stdout, stderr, status = run_dev_compose(env, "-p", "paid-feature-branch", "up", "--build")

      expect(status.success?).to be(true), -> { "stderr: #{stderr}" }
      calls = File.readlines(calls_path).map { |line| JSON.parse(line) }
      expect(calls.first).to eq(
        %w[compose --project-directory] + [ root ] + %w[-f] + [ File.join(root, "docker-compose.yml") ] +
          %w[-p paid-feature-branch up --build]
      )
    end
  end

  # @spec CONTAINER-RUNTIME-072
  it "forwards a non-reserved project name from the project .env" do
    Dir.mktmpdir("dev-compose-spec") do |dir|
      checkout = temporary_checkout(dir, "paid-feature-branch")
      _docker_stub, calls_path = stub_docker(dir)
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "COMPOSE_PROJECT_NAME" => nil }

      _stdout, stderr, status = Open3.capture3(env, File.join(checkout, "bin/dev-compose"), "ps")

      expect(status.success?).to be(true), -> { "stderr: #{stderr}" }
      calls = File.readlines(calls_path)
      expect(calls.length).to eq(1)
      call = JSON.parse(calls.first)
      expect(call).to eq(
        %w[compose --project-name paid-feature-branch --project-directory] + [ checkout ] +
          %w[-f] + [ File.join(checkout, "docker-compose.yml") ] + %w[ps]
      )
    end
  end
end
