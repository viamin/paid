# frozen_string_literal: true

require "rails_helper"
require "json"
require "open3"
require "tmpdir"
require "yaml"

class DevcontainerFile < Pathname
end

RSpec.describe DevcontainerFile, :no_db do
  subject(:devcontainer) do
    source = Rails.root.join(".devcontainer/devcontainer.json").read
    JSON.parse(source.lines.reject { |line| line.lstrip.start_with?("//") }.join)
  end

  let(:compose) do
    YAML.safe_load_file(Rails.root.join(".devcontainer/compose.yaml"), aliases: true)
  end

  let(:oh_my_pi_installer) { Rails.root.join(".devcontainer/install-oh-my-pi.sh").read }
  let(:ponytail_installer) { Rails.root.join(".devcontainer/install-ponytail.sh").read }
  let(:impeccable_installer) { Rails.root.join(".devcontainer/install-impeccable.sh").read }
  let(:token_optimization_setup) { Rails.root.join(".devcontainer/setup-token-optimization.sh").read }

  # @spec CONTAINER-RUNTIME-093
  it "persists remote Docker client TLS files only in the Rails devcontainer" do
    volume = "runner-tls"
    path = "/home/vscode/.local/share/paid/runner-tls"
    expect(compose.fetch("volumes")).to have_key(volume)
    services = compose.fetch("services")
    expect(services.fetch("rails-app").fetch("volumes")).to include("#{volume}:#{path}")
    services.except("rails-app").each_value do |service|
      expect(service.fetch("volumes", [])).not_to include(a_string_starting_with("#{volume}:"))
    end
    expect(devcontainer.fetch("onCreateCommand")).to include("init-agent-volumes.sh")
    expect(Rails.root.join(".devcontainer/init-agent-volumes.sh").read).to include(
      '"$HOME/.local/share/paid/runner-tls"'
    )
  end

  it "installs opencode through the shared contract wrapper" do
    command = devcontainer.fetch("postCreateCommand").fetch("opencode")

    expect(command).to eq("bash scripts/install-from-contract.sh opencode")
  end

  it "installs oh-my-pi through the devcontainer installer" do
    command = devcontainer.fetch("postCreateCommand").fetch("oh-my-pi")
    path = devcontainer.fetch("remoteEnv").fetch("PATH")

    expect(command).to eq("bash .devcontainer/install-oh-my-pi.sh")
    expect(path).to include("/home/vscode/.bun/bin")
  end

  it "pins and verifies the oh-my-pi Bun runtime install" do
    expect(oh_my_pi_installer).to include('BUN_VERSION="${BUN_VERSION:-1.3.14}"')
    expect(oh_my_pi_installer).to include("SHASUMS256.txt")
    expect(oh_my_pi_installer).to include("sha256sum -c -")
    expect(oh_my_pi_installer).not_to include("https://bun.sh/install")
  end

  it "installs Ponytail for the devcontainer agent CLIs" do
    command = devcontainer.fetch("postCreateCommand").fetch("setup")

    expect(command).to include("bash .devcontainer/install-ponytail.sh")
    expect(command).to match(/install-lid\.sh.*install-ponytail\.sh.*configure-llm-tools\.sh/)
    expect(ponytail_installer).to include('STEP_TIMEOUT="${PONYTAIL_STEP_TIMEOUT:-180}"')
    expect(ponytail_installer).to include('timeout -k 10 "$STEP_TIMEOUT" "$@" </dev/null')
    expect(ponytail_installer).to include("known_marketplaces.json")
    expect(ponytail_installer).to include('run_install "Claude Ponytail" install_claude_ponytail')
    expect(ponytail_installer).to include("codex plugin marketplace add DietrichGebert/ponytail")
    expect(ponytail_installer).to include('opencode plugin --global "$PONYTAIL_NPM_PACKAGE"')
    expect(ponytail_installer).to include('omp plugin install "$PONYTAIL_OMP_TARGET"')
  end

  it "installs Impeccable for the devcontainer agent CLIs" do
    command = devcontainer.fetch("postCreateCommand").fetch("setup")

    expect(command).to include("bash .devcontainer/install-impeccable.sh")
    expect(command).to match(/install-ponytail\.sh.*install-impeccable\.sh.*configure-llm-tools\.sh/)
    expect(impeccable_installer).to include('IMPECCABLE_PACKAGE="${IMPECCABLE_PACKAGE:-impeccable@3.5.0}"')
    expect(impeccable_installer).to include('IMPECCABLE_PROVIDERS="${IMPECCABLE_PROVIDERS:-claude,codex,opencode,pi}"')
    expect(impeccable_installer).to include('IMPECCABLE_SCOPE="${IMPECCABLE_SCOPE:-global}"')
    expect(impeccable_installer).to include('npx --yes "$IMPECCABLE_PACKAGE" install')
  end

  # @spec AGENT-HARNESS-008
  it "does not install the RTK OpenCode local plugin" do
    expect(token_optimization_setup).not_to include("--opencode")
  end

  it "detaches plugin install steps from the lifecycle TTY so CLIs exit instead of hanging until timeout" do
    installers = %w[install-compound-engineering.sh install-lid.sh install-ponytail.sh].map do |name|
      Rails.root.join(".devcontainer", name).read
    end

    expect(installers).to all(include("pipefail"))
    expect(installers).to all(include('timeout -k 10 "$STEP_TIMEOUT" "$@" </dev/null 2>&1 | cat'))
  end

  it "configures Git and provisions Docker dependencies on every start" do
    command = devcontainer.fetch("postStartCommand")

    expect(command).to include("git config --local remote.origin.url https://github.com/viamin/paid.git")
    expect(command).to include("git config --local credential.helper '!/usr/bin/gh auth git-credential'")
    expect(command).to include("bash .devcontainer/ensure-networks-and-qdrant.sh")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-023
  it "bounds editor cleanup and exercises its retention and deletion contracts" do
    expect(devcontainer.fetch("postStartCommand")).to include(
      "sudo -n timeout --kill-after=2s 15s ruby .devcontainer/prune-editor-cache.rb --apply",
      "WARNING: editor cache cleanup incomplete; continuing startup"
    )
    output, status = Open3.capture2e(Rails.root.join("bin/rspec").to_s, "--options", "/dev/null",
      Rails.root.join(".devcontainer/test-prune-editor-cache.rb").to_s)
    expect(status).to be_success, output
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "delegates managed startup and preserves executor transition ownership" do
    Dir.mktmpdir do |workspace|
      root = Pathname.new(workspace)
      prepare_startup_workspace(root)

      output, status = Open3.capture2e({ "PATH" => "#{workspace}:#{ENV.fetch("PATH")}" }, "sh", "-c", devcontainer.fetch("postStartCommand"), chdir: workspace)
      expect(status).to be_success, output
      expect(output).to eq("setup\n")

      %w[current.json executor-transition.json].each do |marker|
        owner = root.join("tmp/dev-worker-generations", marker)
        owner.make_symlink("missing")
        output, status = Open3.capture2e({ "PATH" => "#{workspace}:#{ENV.fetch("PATH")}" }, "sh", "-c", devcontainer.fetch("postStartCommand"), chdir: workspace)
        expect(status).to be_success, output
        expect(output).to match(/\A(?:managed-startup|An executor transition[^\n]*)\n\z/)
        owner.delete
      end
    end
  end

  def prepare_startup_workspace(root)
    %w[bin .devcontainer tmp/dev-worker-generations].each { |dir| root.join(dir).mkpath }
    root.join(".devcontainer/ensure-networks-and-qdrant.sh").write("")
    # Never run real editor cleanup while testing application startup.
    root.join("sudo").write("#!/bin/sh\nexit 0\n")
    root.join("sudo").chmod(0o755)
    FileUtils.cp(Rails.root.join(".devcontainer/start-application.sh"), root.join(".devcontainer"))
    { "bin/setup" => "setup", "ruby" => "managed-startup" }.each do |path, message|
      root.join(path).write("#!/bin/sh\necho #{message}\n")
      root.join(path).chmod(0o755)
    end
    expect(system("git", "init", "--quiet", chdir: root.to_s)).to be(true)
  end

  # @spec CONTAINER-RUNTIME-055
  it "mounts only an empty Docker-root measurement directory after explicit daemon-root configuration" do
    rails_app = compose.fetch("services").fetch("rails-app")

    expect(rails_app.fetch("volumes")).to include("${PAID_DOCKER_BACKING_STORE_DAEMON_ROOT:?Set this to Docker info DockerRootDir}/.paid-capacity-probe:/mnt/paid-docker-backing-store:ro")
    expect(rails_app.fetch("volumes")).not_to include("${PAID_DOCKER_BACKING_STORE_HOST_PATH:-/var/lib/docker}:/mnt/paid-docker-backing-store:ro")
    expect(rails_app.fetch("environment").fetch("PAID_DOCKER_BACKING_STORE_PROBE_PATH")).to eq("/mnt/paid-docker-backing-store")
    expect(rails_app.fetch("environment").fetch("PAID_DOCKER_BACKING_STORE_DAEMON_ROOT")).to eq("${PAID_DOCKER_BACKING_STORE_DAEMON_ROOT:?Set this to Docker info DockerRootDir}")
  end
end
