# frozen_string_literal: true

require "rails_helper"

RSpec.describe Knowledge::Collectors::ChurnHotspotCollector, :no_db do
  subject(:collector) do
    described_class.new(
      project: project,
      project_version: project_version,
      collector_run: collector_run
    )
  end

  let(:project) { Struct.new(:id, :worktrees).new(1, worktrees_stub) }
  let(:project_version) { Struct.new(:id).new(1) }
  let(:collector_run) { Struct.new(:id).new(1) }

  let(:revisions_csv) { file_fixture("knowledge/maat_revisions.csv").read }
  let(:scc_by_file_json) { file_fixture("knowledge/scc_by_file.json").read }
  let(:git_log_data) { "--abc123--2025-01-01--Alice\n10\t2\tapp/models/agent_run.rb\n" }
  let(:repo_path) { "/tmp/test-repo" }
  let(:worktree_entry) { Struct.new(:path).new(repo_path) }
  let(:worktrees_stub) do
    ordered = Struct.new(:first).new(worktree_entry)
    Struct.new(:ordered).new(ordered).tap do |stub|
      stub.define_singleton_method(:order) { |*| ordered }
    end
  end

  # Stubs all shell commands: `command -v ruby-maat`, git log, ruby-maat, and scc.
  def stub_collector_commands(git_log: git_log_data, revisions: revisions_csv, scc: scc_by_file_json)
    allow(Open3).to receive(:popen3).and_wrap_original do |_original, *args, **_kwargs, &block|
      command_args = args.first.is_a?(Hash) ? args.drop(1) : args
      stdin_io = Popen3Stub::FakeIO.new
      status = instance_double(Process::Status, success?: true, exitstatus: 0)
      wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)

      stdout_content = if command_args.first == "sh" && command_args.include?("command -v ruby-maat")
        "/usr/local/bin/ruby-maat\n"
      elsif command_args.first == "git" && command_args.include?("log")
        git_log
      elsif command_args.first == "ruby-maat"
        revisions
      elsif command_args.first == "scc"
        scc
      else
        raise "Unexpected command in test: #{command_args.inspect}"
      end

      block.call(stdin_io, Popen3Stub::FakeIO.new(stdout_content), Popen3Stub::FakeIO.new(""), wait_thr)
    end
  end

  def stub_failing_git_command(scc: scc_by_file_json)
    allow(Open3).to receive(:popen3).and_wrap_original do |_original, *args, **_kwargs, &block|
      command_args = args.first.is_a?(Hash) ? args.drop(1) : args
      stdin_io = Popen3Stub::FakeIO.new

      if command_args.first == "sh" && command_args.include?("command -v ruby-maat")
        status = instance_double(Process::Status, success?: true, exitstatus: 0)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new("/usr/local/bin/ruby-maat\n"), Popen3Stub::FakeIO.new(""), wait_thr)
      elsif command_args.first == "git" && command_args.include?("log")
        status = instance_double(Process::Status, success?: false, exitstatus: 1)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new(""), Popen3Stub::FakeIO.new("error"), wait_thr)
      elsif command_args.first == "scc"
        status = instance_double(Process::Status, success?: true, exitstatus: 0)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new(scc), Popen3Stub::FakeIO.new(""), wait_thr)
      else
        raise "Unexpected command in test: #{command_args.inspect}"
      end
    end
  end

  def stub_failing_revisions_command
    allow(Open3).to receive(:popen3).and_wrap_original do |_original, *args, **_kwargs, &block|
      command_args = args.first.is_a?(Hash) ? args.drop(1) : args
      stdin_io = Popen3Stub::FakeIO.new

      if command_args.first == "sh" && command_args.include?("command -v ruby-maat")
        status = instance_double(Process::Status, success?: true, exitstatus: 0)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new("/usr/local/bin/ruby-maat\n"), Popen3Stub::FakeIO.new(""), wait_thr)
      elsif command_args.first == "git" && command_args.include?("log")
        status = instance_double(Process::Status, success?: true, exitstatus: 0)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new(git_log_data), Popen3Stub::FakeIO.new(""), wait_thr)
      elsif command_args.first == "ruby-maat"
        status = instance_double(Process::Status, success?: false, exitstatus: 1)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new(""), Popen3Stub::FakeIO.new("ruby-maat: error"), wait_thr)
      else
        raise "Unexpected command in test: #{command_args.inspect}"
      end
    end
  end

  def stub_failing_scc_command
    allow(Open3).to receive(:popen3).and_wrap_original do |_original, *args, **_kwargs, &block|
      command_args = args.first.is_a?(Hash) ? args.drop(1) : args
      stdin_io = Popen3Stub::FakeIO.new

      if command_args.first == "sh" && command_args.include?("command -v ruby-maat")
        status = instance_double(Process::Status, success?: true, exitstatus: 0)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new("/usr/local/bin/ruby-maat\n"), Popen3Stub::FakeIO.new(""), wait_thr)
      elsif command_args.first == "git" && command_args.include?("log")
        status = instance_double(Process::Status, success?: true, exitstatus: 0)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new(git_log_data), Popen3Stub::FakeIO.new(""), wait_thr)
      elsif command_args.first == "ruby-maat"
        status = instance_double(Process::Status, success?: true, exitstatus: 0)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new(revisions_csv), Popen3Stub::FakeIO.new(""), wait_thr)
      elsif command_args.first == "scc"
        status = instance_double(Process::Status, success?: false, exitstatus: 1)
        wait_thr = instance_double(Process::Waiter, pid: 12345, value: status)
        block.call(stdin_io, Popen3Stub::FakeIO.new(""), Popen3Stub::FakeIO.new("scc: not found"), wait_thr)
      else
        raise "Unexpected command in test: #{command_args.inspect}"
      end
    end
  end

  describe "#collector_type" do
    it "returns 'churn_hotspot'" do
      expect(collector.collector_type).to eq("churn_hotspot")
    end
  end

  describe "#tool_version" do
    it "returns ruby-maat version when available" do
      stub_popen3(%w[ruby-maat --version], stdout: "ruby-maat 1.2.0\n")

      expect(collector.tool_version).to eq("ruby-maat 1.2.0")
    end

    it "returns nil when ruby-maat is not installed" do
      allow(Open3).to receive(:popen3).and_raise(Errno::ENOENT)

      expect(collector.tool_version).to be_nil
    end
  end

  describe "#collect" do
    context "when tools produce valid output" do
      before { stub_collector_commands }

      it "returns artifacts sorted by score (revisions * complexity)" do
        artifacts = collector.collect

        expect(artifacts.size).to eq(5)
        expect(artifacts.first[:identifier]).to eq("app/models/agent_run.rb")
      end

      it "produces artifacts with correct structure" do
        artifact = collector.collect.find { |a| a[:identifier] == "app/models/agent_run.rb" }

        expect(artifact[:artifact_type]).to eq("churn_hotspot")
        expect(artifact[:scope_path]).to eq("app/models/agent_run.rb")
        expect(artifact[:content]).to include("47 revisions")
        expect(artifact[:content]).to include("complexity score 5")
        expect(artifact[:content]).to start_with("Churn hotspot: app/models/agent_run.rb")
      end

      it "populates metadata with revisions, complexity, and rank" do
        artifact = collector.collect.find { |a| a[:identifier] == "app/models/agent_run.rb" }

        expect(artifact[:metadata][:revisions]).to eq(47)
        expect(artifact[:metadata][:complexity]).to eq(5)
        expect(artifact[:metadata][:rank]).to be_a(Integer)
      end

      it "includes summary chunks" do
        artifact = collector.collect.find { |a| a[:identifier] == "app/models/agent_run.rb" }
        chunk = artifact[:chunks].first

        expect(chunk[:chunk_type]).to eq("summary")
        expect(chunk[:content]).to include("47 revisions")
        expect(chunk[:scope_tags]).to eq([ "churn", "hotspot" ])
      end

      it "ranks files by score descending" do
        artifacts = collector.collect
        scores = artifacts.map { |a| a[:metadata][:revisions] * a[:metadata][:complexity] }

        expect(scores).to eq(scores.sort.reverse)
      end

      it "includes files that appear in only one analysis" do
        artifacts = collector.collect
        identifiers = artifacts.map { |a| a[:identifier] }

        expect(identifiers).to include("lib/utils/helper.rb")
        expect(identifiers).to include("config/routes.rb")
      end

      it "omits complexity from revision-only file summaries" do
        artifact = collector.collect.find { |a| a[:identifier] == "lib/utils/helper.rb" }
        chunk = artifact[:chunks].first

        expect(chunk[:content]).to include("5 revisions")
        expect(chunk[:content]).not_to include("complexity")
      end

      it "does not mention revisions for hotspot-only files" do
        artifact = collector.collect.find { |a| a[:identifier] == "config/routes.rb" }
        chunk = artifact[:chunks].first

        expect(chunk[:content]).to include("complexity 2")
        expect(chunk[:content]).not_to include("revisions")
      end
    end

    context "when no repo path is available" do
      let(:worktree_entry) { nil }

      before do
        stub_popen3(%w[sh -c command\ -v\ ruby-maat], stdout: "/usr/local/bin/ruby-maat\n")
        allow(Rails.root).to receive(:join).and_return(Pathname.new("/nonexistent/path"))
      end

      it "raises SkipCollector" do
        expect { collector.collect }.to raise_error(Knowledge::SkipCollector, "repository path not available")
      end
    end

    context "when ruby-maat is not installed" do
      before do
        stub_popen3(%w[sh -c command\ -v\ ruby-maat], stdout: "", stderr: "", success: false, exit_code: 1)
      end

      it "raises SkipCollector" do
        expect { collector.collect }.to raise_error(Knowledge::SkipCollector, "ruby-maat binary not found")
      end
    end

    context "when container infrastructure fails during maat check" do
      before do
        allow(Open3).to receive(:popen3).and_raise(
          Knowledge::ContainerizedRunner::ContainerError, "Container not provisioned"
        )
      end

      it "re-raises the container error" do
        expect { collector.collect }.to raise_error(
          Knowledge::ContainerizedRunner::ContainerError, "Container not provisioned"
        )
      end
    end

    context "when git log fails" do
      before { stub_failing_git_command }

      it "returns complexity-only artifacts with zero revisions" do
        artifacts = collector.collect

        expect(artifacts).not_to be_empty
        artifacts.each do |a|
          expect(a[:metadata][:revisions]).to eq(0)
        end
      end
    end

    context "when all tools produce empty output" do
      before { stub_collector_commands(git_log: "", revisions: "", scc: "") }

      it "returns empty array" do
        expect(collector.collect).to eq([])
      end
    end

    context "when revisions CSV is header-only" do
      before { stub_collector_commands(revisions: "entity,n-revs\n", scc: "[]") }

      it "returns empty array" do
        expect(collector.collect).to eq([])
      end
    end

    context "when ruby-maat fails" do
      before { stub_failing_revisions_command }

      it "raises so CollectorRunner can mark the run as failed" do
        expect { collector.collect }.to raise_error(RuntimeError, /ruby-maat/)
      end
    end

    context "when scc fails" do
      before { stub_failing_scc_command }

      it "raises so CollectorRunner can mark the run as failed" do
        expect { collector.collect }.to raise_error(RuntimeError, /scc/)
      end
    end
  end

  # @spec KNOWLEDGE-014
  describe "#collect_page" do
    before { stub_collector_commands }

    it "visits each ranked file once in bounded pages matching #collect" do
      stub_const("Knowledge::Collectors::ChurnHotspotCollector::FILES_PER_PAGE", 2)
      cursors = []
      all_artifacts = []
      cursor = nil

      loop do
        artifacts, next_cursor = collector.collect_page(cursor: cursor)
        all_artifacts.concat(artifacts)
        break unless next_cursor

        expect(cursors).not_to include(next_cursor)
        cursors << next_cursor
        cursor = next_cursor
      end

      expect(cursors).not_to be_empty
      expect(all_artifacts.map { |a| a[:identifier] }).to eq(collector.collect.map { |a| a[:identifier] })
    end

    it "returns a bounded page and a resume cursor pointing at the last stored file" do
      stub_const("Knowledge::Collectors::ChurnHotspotCollector::FILES_PER_PAGE", 2)

      artifacts, next_cursor = collector.collect_page

      expect(artifacts.size).to eq(2)
      expect(next_cursor).to eq(artifacts.last[:identifier])
    end
  end

  # @spec KNOWLEDGE-014
  describe "#each_page" do
    before { stub_collector_commands }

    it "returns no cursor once every ranked file fits in the page" do
      stub_const("Knowledge::Collectors::ChurnHotspotCollector::FILES_PER_PAGE", 10)

      artifacts, next_cursor = collector.each_page

      expect(next_cursor).to be_nil
      expect(artifacts.size).to eq(5)
    end

    it "resumes from the start rather than skipping files when the cursor file is gone" do
      stub_const("Knowledge::Collectors::ChurnHotspotCollector::FILES_PER_PAGE", 2)

      artifacts, _next_cursor = collector.each_page(cursor: "does/not/exist.rb")

      expect(artifacts.size).to eq(2)
      expect(artifacts.first[:identifier]).to eq(collector.collect.first[:identifier])
    end

    context "when no repo path is available" do
      let(:worktree_entry) { nil }

      before do
        stub_popen3(%w[sh -c command\ -v\ ruby-maat], stdout: "/usr/local/bin/ruby-maat\n")
        allow(Rails.root).to receive(:join).and_return(Pathname.new("/nonexistent/path"))
      end

      it "raises SkipCollector, like #collect" do
        expect { collector.each_page }.to raise_error(Knowledge::SkipCollector, "repository path not available")
      end
    end
  end
end
