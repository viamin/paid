# frozen_string_literal: true

require "rspec"
require "open3"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../../support/exec_tmpdir"

RSpec.describe "Overmind invocation through the supported RubyGems installation" do # rubocop:disable RSpec/DescribeClass
  include ExecTmpdir

  def supervisor_script
    File.expand_path("../../../bin/lib/dev_supervisor.sh", __dir__)
  end

  def repo_root
    File.expand_path("../../..", __dir__)
  end

  def status_table
    "PROCESS PID STATUS\nweb 4242 running\n"
  end

  def write_executable(path, contents)
    File.write(path, contents)
    FileUtils.chmod(0o755, path)
  end

  def wait_until(seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      return true if yield
      sleep 0.1
    end
    false
  end

  def process_start_ticks(pid)
    stat = File.read("/proc/#{pid}/stat")
    stat[stat.rindex(")") + 2..].split.fetch(19).to_i
  end

  def run_supervisor_shell(env, code, chdir: nil)
    Open3.capture2e(env, "bash", "-c", "source \"#{supervisor_script}\"\n#{code}", chdir: chdir || Dir.pwd)
  end

  def entrypoint_status_code(exit_file)
    <<~BASH
      dev_supervisor_resolve_overmind
      out="$(dev_supervisor_overmind_status_output)"
      printf '%s\\n' "$?" > "#{exit_file}"
      printf '%s' "$out"
    BASH
  end

  def discovery_code
    <<~'BASH'
      set -uo pipefail
      APP_ROOT="$PWD"
      log() { printf '%s\n' "$*" >&2; }
      source bin/lib/dev_supervisor.sh
      source bin/lib/dev_worker_admission.sh
      dev_supervisor_resolve_overmind
      worker_admission_discover 10
    BASH
  end

  # A private replica of the overmind RubyGems distribution `bin/dev`
  # installs, built and installed with real RubyGems machinery so PATH
  # resolution goes through the actual generated binstub and gem activation:
  # the gem's launcher probes tmux with `system("which tmux")` — printing the
  # probe result on stdout — then execs its native payload with the prebuilt
  # tmux directory first on PATH, exactly like the published gem.
  def install_fixture_overmind_gem(root, payload: nil, version: "0.0.0")
    source = File.join(root, "gem-source")
    bin_dir = File.join(source, "bin")
    libexec_dir = File.join(source, "libexec")
    prebuilt_dir = File.join(libexec_dir, "prebuilt-tmux", "bin")
    gem_home = File.join(root, "gem-home")
    FileUtils.mkdir_p([ bin_dir, prebuilt_dir, gem_home ])

    File.write(File.join(source, "overmind.gemspec"), <<~GEMSPEC)
      Gem::Specification.new do |spec|
        spec.name = "overmind"
        spec.version = "#{version}"
        spec.author = "spec"
        spec.summary = "overmind launcher replica"
        spec.executables = ["overmind"]
        spec.files = ["bin/overmind", "libexec/overmind", "libexec/prebuilt-tmux/bin/tmux"]
      end
    GEMSPEC

    write_executable(File.join(bin_dir, "overmind"), <<~'RUBY')
      #!/usr/bin/env ruby
      # frozen_string_literal: true

      library_path = File.expand_path("#{File.dirname(__FILE__)}/../libexec")
      overmind_path = File.join(library_path, "overmind")
      tmux_folder = File.join(library_path, "prebuilt-tmux/bin")
      system("which tmux") || File.exist?(File.join(tmux_folder, "tmux")) || abort("tmux not found")
      path_with_tmux = File.exist?(File.join(tmux_folder, "tmux")) ? "#{tmux_folder}:#{ENV["PATH"]}" : ENV["PATH"]
      exec({"PATH" => path_with_tmux}, "#{overmind_path} #{ARGV.join(" ")}")
    RUBY

    write_executable(File.join(libexec_dir, "overmind"), payload || default_fixture_payload)
    write_executable(File.join(prebuilt_dir, "tmux"), "#!/usr/bin/env bash\nexit 0\n")

    build, build_status = Open3.capture2e("gem", "build", "overmind.gemspec", chdir: source)
    raise "fixture gem build failed: #{build}" unless build_status.success?
    install, install_status = Open3.capture2e(
      "gem", "install", "--local", "overmind-#{version}.gem", "--install-dir", gem_home, chdir: source
    )
    raise "fixture gem install failed: #{install}" unless install_status.success?
    gem_home
  end

  # The default native-payload double: records every invocation's argv, PATH
  # head and OVERMIND_SOCKET, then emits the configured status table and exit
  # status so supervisor consumers exercise their real parsing path.
  def default_fixture_payload
    <<~'BASH'
      #!/usr/bin/env bash
      log="${OVERMIND_INVOCATION_LOG:?}"
      printf 'argv=%s\n' "$*" >> "$log"
      printf 'path_first=%s\n' "${PATH%%:*}" >> "$log"
      printf 'socket=%s\n' "${OVERMIND_SOCKET:-}" >> "$log"
      cat "${FIXTURE_STATUS_FILE:-/dev/null}"
      if [ -n "${FIXTURE_STDERR:-}" ]; then printf '%s\n' "$FIXTURE_STDERR" >&2; fi
      exit "${FIXTURE_EXIT:-0}"
    BASH
  end

  def fixture_gem_layout(gem_home)
    gem_root = File.join(gem_home, "gems", "overmind-0.0.0")
    {
      binstub: File.join(gem_home, "bin", "overmind"),
      payload: File.join(gem_root, "libexec", "overmind"),
      prebuilt_dir: File.join(gem_root, "libexec", "prebuilt-tmux", "bin")
    }
  end

  def fixture_env(root, gem_home, stubbin: nil)
    path = [ File.join(gem_home, "bin"), stubbin, ENV.fetch("PATH") ].compact.join(File::PATH_SEPARATOR)
    {
      "PATH" => path,
      "GEM_HOME" => gem_home,
      "GEM_PATH" => gem_home,
      "OVERMIND_SOCKET" => File.join(root, "supervisor.sock"),
      "OVERMIND_INVOCATION_LOG" => File.join(root, "invocation.log"),
      "FIXTURE_STATUS_FILE" => File.join(root, "fixture-status")
    }
  end

  def fixture_status_path(root)
    File.join(root, "fixture-status")
  end

  def invocation_log(root)
    File.join(root, "invocation.log")
  end

  # Copies the shared supervisor and admission tooling into a temporary
  # workspace so bin/dev, discovery and the copied entrypoints run from the
  # same relative layout the repository uses.
  def copy_supervisor_tooling(root)
    destination = File.join(root, "bin", "lib")
    FileUtils.mkdir_p(destination)
    %w[dev_supervisor.sh dev_worker_admission.sh worker_admission.rb worker_admission_cohort.rb worker_admission_drain.rb worker_admission_pidfd.rb].each do |name|
      FileUtils.cp(File.join(repo_root, "bin", "lib", name), File.join(destination, name))
    end
    paid_lib = File.join(root, "lib", "paid")
    FileUtils.mkdir_p(paid_lib)
    %w[temporal_worker_config.rb worker_admission.rb worker_admission].each do |name|
      FileUtils.cp_r(File.join(repo_root, "lib", "paid", name), paid_lib)
    end
    FileUtils.cp(File.join(repo_root, "bin", "dev"), File.join(root, "bin", "dev"))
    FileUtils.chmod(0o755, File.join(root, "bin", "dev"))
    destination
  end

  def start_fixture_worker(root, mode)
    worker = File.join(root, "bin", "temporal_worker")
    FileUtils.mkdir_p(File.join(root, "bin"))
    write_executable(worker, "#!/usr/bin/env ruby\nsleep 120\n")
    pid = spawn("ruby", "bin/temporal_worker", "--mode=#{mode}", chdir: root, out: File::NULL, err: File::NULL)
    raise "fixture #{mode} worker did not start" unless wait_until(10) do
      File.read("/proc/#{pid}/cmdline").include?("--mode=#{mode}")
    rescue StandardError
      false
    end
    pid
  end

  def stop_fixture_workers(pids)
    pids.each do |pid|
      Process.kill("KILL", pid)
    rescue StandardError
      nil
    end
    pids.each do |pid|
      Process.wait(pid)
    rescue StandardError
      nil
    end
  end

  describe "the resolved native payload" do
    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "selects the same prerelease payload and tmux as the generated launcher" do
      Dir.mktmpdir("overmind-versions", exec_tmpdir) do |dir|
        install_fixture_overmind_gem(dir, version: "2.5.1")
        gem_home = install_fixture_overmind_gem(dir, version: "2.6.0.pre")
        env = fixture_env(dir, gem_home)
        File.write(fixture_status_path(dir), status_table)

        output, status = run_supervisor_shell(env, "dev_supervisor_run_clean overmind status", chdir: dir)
        expect(status.success?).to be(true), output
        launcher_log = File.read(invocation_log(dir))
        expect(launcher_log).to include("overmind-2.6.0.pre/libexec/prebuilt-tmux/bin")
        File.write(invocation_log(dir), "")

        output, status = run_supervisor_shell(env, <<~BASH, chdir: dir)
          dev_supervisor_resolve_overmind
          printf '%s\\n' "$DEV_SUPERVISOR_OVERMIND_COMMAND"
          dev_supervisor_overmind_status_output
        BASH
        expect(status.success?).to be(true), output
        expect(output.lines.first.chomp).to eq(File.join(gem_home, "gems", "overmind-2.6.0.pre", "libexec", "overmind"))
        expect(File.read(invocation_log(dir))).to eq(launcher_log)
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "emits strictly parseable status without the launcher's tmux probe preamble" do
      Dir.mktmpdir("overmind-fixture", exec_tmpdir) do |dir|
        stubbin = File.join(dir, "stubbin")
        FileUtils.mkdir_p(stubbin)
        # A tmux on PATH makes the launcher-side `system("which tmux")` probe
        # print its result, reproducing the real gem's stdout pollution even
        # where the host has no tmux installed.
        write_executable(File.join(stubbin, "tmux"), "#!/usr/bin/env bash\nexit 0\n")
        gem_home = install_fixture_overmind_gem(dir)
        layout = fixture_gem_layout(gem_home)
        File.write(fixture_status_path(dir), status_table)
        env = fixture_env(dir, gem_home, stubbin: stubbin)

        launcher_output, launcher_status = run_supervisor_shell(env, "dev_supervisor_run_clean overmind status", chdir: dir)
        expect(launcher_status.exitstatus).to eq(0)
        expect(launcher_output.lines.first.chomp).to eq(File.join(stubbin, "tmux"))

        output, = run_supervisor_shell(env, entrypoint_status_code(File.join(dir, "status-exit")), chdir: dir)
        expect(File.read(File.join(dir, "status-exit")).strip).to eq("0")
        expect(output.lines.first.chomp).to eq("PROCESS PID STATUS")
        expect(output).to include("web 4242 running")
        expect(File.read(invocation_log(dir))).to include("path_first=#{layout[:prebuilt_dir]}")
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "preserves exact arguments, socket binding and the gem's prebuilt tmux PATH" do
      Dir.mktmpdir("overmind-fixture", exec_tmpdir) do |dir|
        gem_home = install_fixture_overmind_gem(dir)
        layout = fixture_gem_layout(gem_home)
        File.write(fixture_status_path(dir), status_table)
        env = fixture_env(dir, gem_home)

        output, status = run_supervisor_shell(env, <<~BASH, chdir: dir)
          dev_supervisor_resolve_overmind
          dev_supervisor_run_overmind "${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind}" start \
            --timeout 35 --can-die jobs,worker_poll -f Procfile.dev --detach
        BASH
        expect(status.exitstatus).to eq(0), output
        log = File.read(invocation_log(dir))
        expect(log).to include("argv=start --timeout 35 --can-die jobs,worker_poll -f Procfile.dev --detach\n")
        expect(log).to include("path_first=#{layout[:prebuilt_dir]}\n")
        expect(log).to include("socket=#{File.join(dir, 'supervisor.sock')}\n")
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "preserves the payload's exit status and error output" do
      Dir.mktmpdir("overmind-fixture", exec_tmpdir) do |dir|
        gem_home = install_fixture_overmind_gem(dir)
        File.write(fixture_status_path(dir), status_table)
        env = fixture_env(dir, gem_home).merge("FIXTURE_EXIT" => "42", "FIXTURE_STDERR" => "supervisor control failed")

        output, = run_supervisor_shell(env, entrypoint_status_code(File.join(dir, "status-exit")), chdir: dir)
        expect(File.read(File.join(dir, "status-exit")).strip).to eq("42")
        expect(output).to include("supervisor control failed")
        expect(output).to include(status_table)
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "keeps malformed, unknown and empty payload output unavailable" do
      Dir.mktmpdir("overmind-fixture", exec_tmpdir) do |dir|
        gem_home = install_fixture_overmind_gem(dir)
        env = fixture_env(dir, gem_home)

        {
          "malformed table" => "PROCESS PID STATUS\nunexpected trailing row\n",
          "empty output" => "",
          "unknown preamble" => "/usr/bin/other\n#{status_table}",
          "repeated preamble" => "/usr/bin/tmux\n/usr/bin/tmux\n#{status_table}"
        }.each do |description, status_text|
          File.write(fixture_status_path(dir), status_text)
          output, status = run_supervisor_shell(env, <<~BASH, chdir: dir)
            dev_supervisor_resolve_overmind
            out="$(dev_supervisor_overmind_status_output)" || true
            dev_supervisor_overmind_status_well_formed "$out"
          BASH
          expect(status.exitstatus).to eq(1), "#{description} was accepted: #{output}"
        end
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "keeps the PATH command when overmind is not the generated launcher" do
      Dir.mktmpdir("overmind-fixture", exec_tmpdir) do |dir|
        stubbin = File.join(dir, "stubbin")
        FileUtils.mkdir_p(stubbin)
        write_executable(File.join(stubbin, "overmind"), <<~BASH)
          #!/usr/bin/env bash
          printf 'argv:%s\n' "$*" >> "#{File.join(dir, 'stub-calls')}"
          printf 'PROCESS PID STATUS\nweb 7 running\n'
        BASH
        env = { "PATH" => "#{stubbin}:#{ENV.fetch('PATH')}", "OVERMIND_SOCKET" => File.join(dir, "supervisor.sock") }

        output, status = run_supervisor_shell(env, <<~BASH, chdir: dir)
          dev_supervisor_resolve_overmind
          printf 'resolved:%s\n' "${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind}"
          out="$(dev_supervisor_overmind_status_output)"
          printf '%s' "$out"
        BASH
        expect(status.exitstatus).to eq(0), output
        expect(output).to include("resolved:overmind")
        expect(output).to include("PROCESS PID STATUS\nweb 7 running")
        expect(File.read(File.join(dir, "stub-calls"))).to include("argv:status")
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "keeps the launcher invocation when the gem payload cannot be resolved" do
      Dir.mktmpdir("overmind-fixture", exec_tmpdir) do |dir|
        gem_home = install_fixture_overmind_gem(dir, payload: "#!/usr/bin/env bash\nexit 0\n")
        FileUtils.rm_f(fixture_gem_layout(gem_home)[:payload])
        env = fixture_env(dir, gem_home)

        output, = run_supervisor_shell(env,
          'dev_supervisor_resolve_overmind; printf "resolved:%s\n" "${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind}"',
          chdir: dir)
        expect(output).to include("resolved:overmind")
      end
    end
  end

  describe "worker cohort discovery through the normal entrypoint" do
    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "resolves the actual worker cohort with the supported tool installation" do
      Dir.mktmpdir("overmind-discovery", exec_tmpdir) do |dir|
        gem_home = install_fixture_overmind_gem(dir)
        copy_supervisor_tooling(dir)
        workers = { "poll" => start_fixture_worker(dir, "poll"), "agent" => start_fixture_worker(dir, "agent") }
        begin
          File.write(fixture_status_path(dir),
            "PROCESS PID STATUS\n" + workers.map { |role, pid| "worker_#{role} #{pid} running\n" }.join)
          env = fixture_env(dir, gem_home)

          output, status = run_supervisor_shell(env, discovery_code, chdir: dir)
          expect(status.exitstatus).to eq(0), output
          cohort = JSON.parse(output)
          expect(cohort.keys.sort).to eq(%w[agent poll])
          workers.each do |role, pid|
            expect(cohort[role]).to eq({ "pid" => pid, "start_ticks" => process_start_ticks(pid) })
          end
        ensure
          stop_fixture_workers(workers.values)
        end
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "defers discovery when the supported tool reports unknown status output" do
      Dir.mktmpdir("overmind-discovery", exec_tmpdir) do |dir|
        gem_home = install_fixture_overmind_gem(dir)
        copy_supervisor_tooling(dir)
        File.write(fixture_status_path(dir), "/usr/bin/other\n#{status_table}")
        env = fixture_env(dir, gem_home)

        output, status = run_supervisor_shell(env, discovery_code, chdir: dir)
        expect(status.exitstatus).to eq(1)
        expect(JSON.parse(output)["reason"]).to eq("unknown supervisor status format")
      end
    end
  end

  describe "bin/dev with the supported installation" do
    # A verb-dispatching payload for the bin/dev entrypoint: start creates the
    # control socket and the running marker, status reports the table while
    # the session is up, quit tears both down.
    def bin_dev_fixture_payload(root)
      started_marker = File.join(root, "overmind-start-ran")
      <<~BASH
        #!/usr/bin/env bash
        log="${OVERMIND_INVOCATION_LOG:?}"
        printf 'argv=%s\\n' "$*" >> "$log"
        printf 'path_first=%s\\n' "${PATH%%:*}" >> "$log"
        case "$1" in
          start)
            touch "#{started_marker}"
            ruby -rsocket -e 'path = ENV.fetch("OVERMIND_SOCKET"); File.unlink(path) if File.exist?(path); UNIXServer.open(path) { |s| s.close }'
            exit 0
            ;;
          status)
            if [ -e "#{started_marker}" ]; then
              printf 'PROCESS PID STATUS\\nweb 4242 running\\n'
              exit 0
            fi
            exit 1
            ;;
          quit) rm -f "#{started_marker}" "${OVERMIND_SOCKET:-}"; exit 0 ;;
        esac
        exit 0
      BASH
    end

    def prepare_bin_dev_fixture(dir)
      stubbin = File.join(dir, "stubbin")
      FileUtils.mkdir_p(stubbin)
      write_executable(File.join(stubbin, "tmux"), "#!/usr/bin/env bash\nexit 0\n")
      gem_home = install_fixture_overmind_gem(dir, payload: bin_dev_fixture_payload(dir))
      copy_supervisor_tooling(dir)
      FileUtils.mkdir_p(File.join(dir, "config"))
      FileUtils.cp(File.join(repo_root, "config", "overmind.tmux.conf"), File.join(dir, "config", "overmind.tmux.conf"))
      File.write(fixture_status_path(dir), status_table)
      env = fixture_env(dir, gem_home, stubbin: stubbin).merge(
        "SKIP_DEV_CLEANUP" => "1",
        "DEV_SUPERVISOR_FAST_DIAGNOSTICS" => "1",
        "DEV_SUPERVISOR_MONITOR_INTERVAL" => "0.05"
      )
      [ env, fixture_gem_layout(gem_home) ]
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "starts the supervisor through the resolved payload without the launcher preamble" do
      Dir.mktmpdir("overmind-dev", exec_tmpdir) do |dir|
        env, layout = prepare_bin_dev_fixture(dir)
        begin
          stdout, stderr, status = Open3.capture3(env, File.join(dir, "bin", "dev"), chdir: dir)
          expect(status.success?).to be(true), -> { "stdout: #{stdout}\nstderr: #{stderr}" }
          expect(File.exist?(File.join(dir, "overmind-start-ran"))).to be(true)
          expect(stdout).not_to match(%r{^/.*/tmux$})
          log = File.read(invocation_log(dir))
          expect(log).to match(/^argv=start --timeout \d+ --can-die /)
          expect(log).to include("path_first=#{layout[:prebuilt_dir]}\n")
        ensure
          socket = File.join(dir, "supervisor.sock")
          File.delete(socket) if File.exist?(socket)
        end
      end
    end
  end

  describe "with the real supported installation" do
    # `bundle exec` rewrites GEM_HOME/GEM_PATH to the application bundle,
    # where the standalone Overmind gem is deliberately absent (running the
    # real binstub under Bundler fails by design). Reconstruct the pre-Bundler
    # gem environment the real `bin/dev` shell uses so the guard and the live
    # sessions resolve the same installation the devcontainer installs.
    def development_shell_gem_env
      original = begin
        require "bundler"
        Bundler::ORIGINAL_ENV
      rescue StandardError
        nil
      end
      original = ENV if original.nil? || original.empty?
      { "GEM_HOME" => original["GEM_HOME"], "GEM_PATH" => original["GEM_PATH"] }
    end

    def resolved_real_payload(env = development_shell_gem_env)
      output, status = Open3.capture2e(env, "bash", "-c",
        "source \"#{supervisor_script}\"; dev_supervisor_resolve_overmind; printf '%s\\n' \"${DEV_SUPERVISOR_OVERMIND_COMMAND:-}\"")
      return nil unless status.success?

      command = output.strip
      return nil if command == "overmind" || command.empty? || !File.executable?(command)

      command
    end

    # Query RubyGems independently: an installed gem with a changed launcher
    # must fail resolution assertions, never masquerade as an absent tool.
    def expected_real_payload(env = development_shell_gem_env)
      output, status = run_supervisor_shell(env, <<~BASH)
        dev_supervisor_run_clean ruby -e '
          exit 3 if Gem::Specification.find_all_by_name("overmind", ">= 0.a").empty?
          Gem.activate_bin_path("overmind", "overmind", ">= 0.a")
          spec = Gem.loaded_specs.fetch("overmind")
          print File.join(spec.full_gem_path, "libexec", "overmind")
        '
      BASH
      return nil if status.exitstatus == 3

      expect(status.success?).to be(true), output
      output.strip
    end

    def expect_real_installation(env = development_shell_gem_env)
      expected = expected_real_payload(env)
      if ENV["REQUIRE_REAL_OVERMIND"] == "1"
        expect(expected).not_to be_nil, "CI requires the installed Overmind gem"
      else
        skip "the supported Overmind installation is not available (#5534)" if expected.nil?
      end
      expect(resolved_real_payload(env)).to eq(expected)
    end

    def require_real_tmux
      available = real_tmux_available?
      if ENV["REQUIRE_REAL_OVERMIND"] == "1"
        expect(available).to be(true), "CI requires tmux for live supervisor sessions"
      else
        skip "tmux is not available for a live supervisor session (#5534)" unless available
      end
    end

    def real_tmux_available?
      _out, status = Open3.capture2e("bash", "-c", "command -v tmux >/dev/null 2>&1 && tmux -V")
      status.success?
    end

    def real_session_env(dir)
      {
        "OVERMIND_SOCKET" => File.join(dir, "supervisor.sock"),
        "PATH" => ENV.fetch("PATH")
      }.merge(development_shell_gem_env)
    end

    def start_real_session(dir, env, procfile)
      File.write(File.join(dir, "Procfile"), procfile)
      output, status = Open3.capture2e(env, "bash", "-c", <<~BASH, chdir: dir)
        source "#{supervisor_script}"
        dev_supervisor_resolve_overmind
        dev_supervisor_run_overmind "${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind}" start -D -f Procfile
      BASH
      expect(status.success?).to be(true), output
      expect(wait_until(20) { File.socket?(File.join(dir, "supervisor.sock")) }).to be(true)
    end

    def stop_real_session(dir)
      socket = File.join(dir, "supervisor.sock")
      Open3.capture2e(real_session_env(dir), "bash", "-c", <<~BASH, chdir: dir)
        source "#{supervisor_script}"
        dev_supervisor_resolve_overmind
        dev_supervisor_run_overmind "${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind}" quit >/dev/null 2>&1 || true
      BASH
      wait_until(10) { !File.exist?(socket) }
      Dir["/tmp/tmux-#{Process.uid}/overmind-#{File.basename(dir)}-*"].each do |tmux_socket|
        system("tmux", "-S", tmux_socket, "kill-server", out: File::NULL, err: File::NULL)
        File.delete(tmux_socket) if File.exist?(tmux_socket)
      end
      File.delete(socket) if File.exist?(socket)
    end

    def live_session_status_code(dir)
      <<~BASH
        dev_supervisor_resolve_overmind
        out="$(dev_supervisor_overmind_status_output)"
        printf '%s\\n' "$?" > "#{File.join(dir, 'status-exit')}"
        dev_supervisor_overmind_status_well_formed "$out"
        printf '%s\\n' "$?" > "#{File.join(dir, 'well-formed')}"
        printf '%s' "$out"
      BASH
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "detects an installed gem independently of an unrecognized launcher" do
      Dir.mktmpdir("overmind-unrecognized", exec_tmpdir) do |dir|
        gem_home = install_fixture_overmind_gem(dir)
        layout = fixture_gem_layout(gem_home)
        write_executable(layout[:binstub], "#!/usr/bin/env ruby\nabort 'unrecognized launcher'\n")

        env = fixture_env(dir, gem_home)
        expect(expected_real_payload(env)).to eq(layout[:payload])
        expect { expect_real_installation(env) }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "resolves the installed gem's own payload path rather than silently falling back" do
      expect_real_installation
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "omits the real launcher's tmux probe prefix while preserving its errors" do
      expect_real_installation

      Dir.mktmpdir("overmind-real", exec_tmpdir) do |dir|
        env = real_session_env(dir)

        launcher_output, launcher_status = run_supervisor_shell(env, "dev_supervisor_run_clean overmind status", chdir: dir)
        expect(launcher_status.exitstatus).to eq(1)
        expect(launcher_output.lines.first.chomp).to match(%r{\A/\S*/tmux\z})
        expect(launcher_output).to include("dial unix")

        output, = run_supervisor_shell(env, entrypoint_status_code(File.join(dir, "status-exit")), chdir: dir)
        expect(File.read(File.join(dir, "status-exit")).strip).to eq("1")
        expect(output).not_to include("tmux")
        expect(output).to include("dial unix")
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "yields a strictly parseable status response from a live real session" do
      expect_real_installation
      require_real_tmux

      Dir.mktmpdir("overmind-live", exec_tmpdir) do |dir|
        env = real_session_env(dir)
        begin
          start_real_session(dir, env, "web: sleep 60\n")

          output, = run_supervisor_shell(env, live_session_status_code(dir), chdir: dir)
          expect(File.read(File.join(dir, "status-exit")).strip).to eq("0")
          expect(File.read(File.join(dir, "well-formed")).strip).to eq("0")
          expect(output.lines.first.split).to eq(%w[PROCESS PID STATUS])
          expect(output).to match(/^web\s+\d+\s+running$/)
        ensure
          stop_real_session(dir)
        end
      end
    end

    def expect_live_worker_identity(cohort, dir)
      cohort.each do |role, identity|
        pid = identity["pid"]
        expect(File.read("/proc/#{pid}/cmdline")).to include("--mode=#{role}")
        expect(File.realpath("/proc/#{pid}/cwd")).to eq(File.realpath(dir))
        expect(identity["start_ticks"]).to eq(process_start_ticks(pid))
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
    it "discovers the live worker cohort through the normal entrypoint" do
      expect_real_installation
      require_real_tmux

      Dir.mktmpdir("overmind-cohort", exec_tmpdir) do |dir|
        copy_supervisor_tooling(dir)
        write_executable(File.join(dir, "bin", "temporal_worker"), "#!/usr/bin/env ruby\nsleep 120\n")
        env = real_session_env(dir)
        begin
          start_real_session(dir, env,
            "worker_poll: ruby bin/temporal_worker --mode=poll\nworker_agent: ruby bin/temporal_worker --mode=agent\n")

          output, status = Open3.capture2e(env, "bash", "-c", discovery_code, chdir: dir)
          expect(status.success?).to be(true), output
          cohort = JSON.parse(output)
          expect(cohort.keys.sort).to eq(%w[agent poll])
          expect_live_worker_identity(cohort, dir)
        ensure
          stop_real_session(dir)
        end
      end
    end
  end
end
