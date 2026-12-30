# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_executor_preflight"

RSpec.describe Paid::DevExecutorPreflight do
  let(:root) { Dir.mktmpdir("executor") }
  let(:target) { File.join(root, "accepted") }
  let(:state) do
    { "target" => target, "revision" => revision, "verification" => proof, "readiness" => File.join(target, "tmp/executor"),
      "old" => { "agent" => { "revision" => previous, "service_identity" => "services" } } }
  end
  let(:controller) { described_class.new(root, state, environment: { "RAILS_ENV" => "development" }) }

  before do
    FileUtils.mkdir_p([ directory, target ], mode: 0o700)
  end

  after { FileUtils.remove_entry(root) }

  def revision = "b" * 40
  def previous = "a" * 40
  def proof = File.join(root, "proof.json")
  def directory = File.join(root, "tmp/dev-worker-generations")
  def receipt = File.join(directory, "executor-preflight.json")
  def error = Paid::WorkerAdmission::AdmissionError

  def git(*args)
    env = ENV.keys.grep(/\AGIT_/).to_h { |key| [ key, nil ] }
    output, status = Open3.capture2(env, "git", "-C", root, *args, err: File::NULL)
    raise "fixture Git operation failed" unless status.success?

    output.strip
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "checks the actual Git worktree, revision and cleanliness" do
    git("init")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.test")
    git("config", "core.hooksPath", File.join(root, ".git/hooks"))
    File.write(File.join(root, "file.rb"), "original")
    git("add", "file.rb")
    git("commit", "-m", "test: create executor fixture")
    sha = git("rev-parse", "HEAD")
    Dir.rmdir(target)
    git("worktree", "add", "--detach", target, sha)
    ready = described_class.new(root, state.merge("revision" => sha), environment: { "RAILS_ENV" => "development" })
    expect(ready.validate_target).to eq(target)
    expect { described_class.new(root, state.merge("target" => root), environment: {}).validate_target }.to raise_error(error, /separate/)
    File.write(File.join(target, "file.rb"), "changed")
    expect { ready.validate_target }.to raise_error(error, /clean and fixed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects a readiness path redirected through the target tmp directory" do
    File.symlink(root, File.join(target, "tmp"))
    allow(controller).to receive(:git).and_return(target, root, root, revision, "")
    expect { controller.validate_target }.to raise_error(error, /private directory/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects a different repository and invalid revisions before inspecting the checkout" do
    allow(controller).to receive(:git).and_return(target, root, target)
    expect { controller.validate_target }.to raise_error(error, /another repository/)
    expect { described_class.new(root, state.merge("revision" => "HEAD")) }.to raise_error(error, /exact/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects a subdirectory of the editing checkout even when Git resolves the same revision" do
    allow(controller).to receive(:git).with(target, "rev-parse", "--show-toplevel").and_return(root)
    expect { controller.validate_target }.to raise_error(error, /separate exact executor worktree/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "rejects a changed configuration link even when its target is the original file" do
    path = File.join(root, ".env")
    File.write(path, "fixture")
    File.symlink(path, File.join(target, ".env"))
    info = File.stat(path)
    state["configuration"] = { ".env" => [ info.dev, info.ino, info.size, (info.mtime.to_r * 1_000_000_000).to_i ] }
    expect { controller.verify_configuration }.not_to raise_error
    File.write(path, "changed fixture")
    expect { controller.verify_configuration }.to raise_error(error, /configuration changed/)
  end

  context "with retained main verification" do
    let(:workflows) { { ".github/workflows/ci.yml" => [ "test" ], ".github/workflows/system_tests.yml" => [ "system" ] } }
    let(:policy) { { "required_workflows" => workflows, "max_age_seconds" => 604_800 } }
    let(:runs) { workflows.keys.each_with_index.map { |path, index| { "id" => index + 10, "path" => path, "run_attempt" => 1 } } }
    let(:actual) do
      runs.map do |run|
        run.merge("head_sha" => revision, "head_branch" => "main", "event" => "push", "status" => "completed",
                  "conclusion" => "success", "updated_at" => Time.now.utc.iso8601)
      end
    end
    let(:jobs) { workflows.values.flatten.map { |name| { "name" => name, "status" => "completed", "conclusion" => "success" } } }
    let(:listing) { { "total_count" => 1, "workflow_runs" => [ actual.first ] } }

    before do
      Paid::WorkerAdmission.write_json(proof, source_sha: revision, verified_runs: runs)
      allow(controller).to receive(:git).with(target, "show", "#{revision}:.github/test-impact-policy.json").and_return(JSON.generate(policy))
      allow(controller).to receive(:fetch) do |endpoint|
        case endpoint
        when "actions/runs/10" then actual.first
        when "actions/runs/11" then actual.last
        when "actions/workflows/ci.yml/runs?event=push&head_sha=#{revision}&per_page=100" then listing
        when "actions/workflows/system_tests.yml/runs?event=push&head_sha=#{revision}&per_page=100"
          { "total_count" => 1, "workflow_runs" => [ actual.last ] }
        when %r{\Aactions/runs/1[01]/attempts/1/jobs\?per_page=100\z} then { "total_count" => jobs.size, "jobs" => jobs }
        else raise "unexpected request"
        end
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "verifies the latest successful main attempts and requires private evidence" do
      expect(controller.verify_evidence).to eq("source_sha" => revision, "verified_runs" => runs)
      [ 0o644, 0o640, 0o606, 0o666 ].each do |mode|
        File.chmod(mode, proof)
        expect { controller.verify_evidence }.to raise_error(error, /private/)
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "refuses stale, superseded, failed and pull request runs" do
      { "run_attempt" => 2, "event" => "pull_request", "head_branch" => "feature", "conclusion" => "failure",
        "updated_at" => "2020-01-01T00:00:00Z" }.each do |field, value|
        original = actual.first.fetch(field)
        actual.first[field] = value
        expect { controller.verify_evidence }.to raise_error(error, /verification/)
        actual.first[field] = original
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "rejects incomplete inventories and missing, skipped or duplicate required jobs" do
      listing["total_count"] = 2
      expect { controller.verify_evidence }.to raise_error(error, /latest main workflow/)
      listing["total_count"] = 1
      jobs.first["conclusion"] = "skipped"
      expect { controller.verify_evidence }.to raise_error(error, /did not execute/)
      jobs.first["conclusion"] = "success"
      jobs << jobs.first
      expect { controller.verify_evidence }.to raise_error(error, /did not execute/)
      jobs.shift(2)
      expect { controller.verify_evidence }.to raise_error(error, /did not execute/)
    end
  end

  context "with a target Rails probe" do
    let(:result) do
      { "service_identity" => "services", "unknown_jobs" => [], "active_runs" => 0, "executing_jobs" => 0,
        "deployment_revision" => "development:#{revision}:#{Digest::SHA256.hexdigest("")}" }
    end
    let(:changed) { "app/temporal/workflows/agent_execution_workflow.rb\0config/temporal_patch_guards.yml\0" }

    before do
      allow(controller).to receive(:git).with(target, "diff", "--name-only", "-z", "--no-renames", previous, revision, "--",
        "app/temporal/workflows", "config/temporal_patch_guards.yml").and_return(changed)
      allow(controller).to receive(:git).with(target, "cat-file", "-s", "#{previous}:config/temporal_patch_guards.yml").and_return("13")
      allow(controller).to receive(:git).with(target, "show", "#{previous}:config/temporal_patch_guards.yml").and_return("workflows: {}")
      allow(controller).to receive(:command).and_return("executor_preflight:#{JSON.generate(result)}")
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016
    it "requires live replay for supported changes and passes the committed registry to the target" do
      expect { controller.preflight(idle: true) }.to raise_error(error, /replay qualification/)
      expect(File).not_to exist(receipt)
      result["workflow_replay"] = []
      allow(controller).to receive(:command).and_return("executor_preflight:#{JSON.generate(result)}")
      expect(controller.preflight(idle: true)).to eq(result)
      expect(controller).to have_received(:command).with("bin/rails", "runner", end_with("dev_executor_probe.rb"),
        cwd: target, timeout: 60, environment: hash_including("PAID_EXECUTOR_REPLAY_REQUIRED" => "true",
        "PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS" => "workflows: {}", "GOOD_JOB_EXECUTION_MODE" => "external")).twice
      expect(JSON.parse(File.read(receipt))).to eq(result)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "rejects an oversized old registry before reading its contents" do
      allow(controller).to receive(:git).with(target, "cat-file", "-s", anything).and_return("65537")
      expect(controller).not_to receive(:git).with(target, "show", anything)
      expect { controller.preflight(idle: true) }.to raise_error(error, /registry exceeds/)
    end

    context "with unsupported workflow changes" do
      let(:changed) { "app/temporal/workflows/github_poll_workflow.rb\0" }

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
      it "defers before starting the target" do
        expect(controller).not_to receive(:command)
        expect { controller.preflight(idle: true) }.to raise_error(error, /replay source changed/)
      end
    end

    context "with unchanged workflows" do
      let(:changed) { "" }

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
      it "clears inherited replay settings and blocks active work only at the idle boundary" do
        result["active_runs"] = 1
        allow(controller).to receive(:command).and_return("executor_preflight:#{JSON.generate(result)}")
        expect(controller.preflight(idle: false)).to eq(result)
        expect { controller.preflight(idle: true) }.to raise_error(error, /admitted work/)
        expect(controller).to have_received(:command).with("bundle", "check", cwd: target, timeout: 60,
          environment: hash_including("PAID_EXECUTOR_REPLAY_REQUIRED" => "false", "PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS" => nil)).twice
      end
    end
  end
end
