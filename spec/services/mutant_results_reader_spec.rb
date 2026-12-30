# frozen_string_literal: true

require "rails_helper"

RSpec.describe MutantResultsReader do
  describe ".read_in_container" do # @spec QUALITY-LOOPS-014
    it "reads the timestamped Mutant report without looking on the host" do
      executor = instance_double(Containers::Provision)
      yaml = YAML.dump("ran_at" => Time.utc(2026, 12, 30), "total_mutations" => 4, "killed" => 3,
        "alive" => 1, "errored" => 0, "alive_mutations" => [])
      allow(executor).to receive(:execute).and_return(Containers::Provision::Result.success(
        stdout: "run.yml\n#{yaml}", stderr: "", exit_code: 0))
      expect(described_class.read_in_container(&executor.method(:execute))).to include(total_mutations: 4, killed_mutations: 3,
        source_path: ".mutant/results/run.yml", errored: 0)
    end

    it "retries a successful reader with an empty response without rerunning the mutation command" do
      executor = instance_double(Containers::Provision)
      allow(executor).to receive(:execute).and_return(
        Containers::Provision::Result.success(stdout: "", stderr: "", exit_code: 0),
        Containers::Provision::Result.success(stdout: "run.yml\ntotal_mutations: 3\nkilled: 3", stderr: "", exit_code: 0))
      expect(described_class.read_in_container(&executor.method(:execute))).to include(total_mutations: 3)
      expect(executor).to have_received(:execute).with(array_including("python3"), stream: false, timeout: be <= 30).twice
    end

    it "waits for a late report inside the workspace and rejects symlinks" do
      Dir.mktmpdir do |workspace|
        directory = File.join(workspace, ".mutant/results")
        writer = Thread.new do
          sleep 0.2
          FileUtils.mkdir_p(directory)
          File.write(File.join(directory, "run.yml"), "total_mutations: 3\nkilled: 2\n")
        end
        read = lambda do |command, **|
          stdout, stderr, status = Open3.capture3(*command, chdir: workspace)
          next Containers::Provision::Result.success(stdout:, stderr:, exit_code: 0) if status.success?

          Containers::Provision::Result.failure(error: "unavailable", stdout:, stderr:, exit_code: status.exitstatus)
        end
        expect(described_class.read_in_container(&read)).to include(total_mutations: 3, killed_mutations: 2)
        writer.value
        File.rename(File.join(directory, "run.yml"), File.join(workspace, "report"))
        File.symlink(File.join(workspace, "report"), File.join(directory, "run.yml"))
        expect(described_class.read_in_container(&read)).to be_nil
      end
    end

    it "rejects impossible counts and invalid report data" do
      executor = instance_double(Containers::Provision)
      allow(executor).to receive(:execute).and_return(
        Containers::Provision::Result.success(stdout: "run.yml\ntotal_mutations: 2\nkilled: 3", stderr: "", exit_code: 0),
        Containers::Provision::Result.success(stdout: "run.yml\n--- !ruby/object:Class {}", stderr: "", exit_code: 0))
      expect(described_class.read_in_container(&executor.method(:execute))).to be_nil
      expect(described_class.read_in_container(&executor.method(:execute))).to be_nil
    end

    it "rejects an unprintable report without raising" do
      executor = instance_double(Containers::Provision)
      allow(executor).to receive(:execute).and_return(
        Containers::Provision::Result.success(stdout: "run.yml\ntotal_mutations: \xC3\x28".dup.force_encoding("UTF-8"),
          stderr: "", exit_code: 0))
      expect(described_class.read_in_container(&executor.method(:execute))).to be_nil
    end
  end

  describe ".scoring_rejection" do # @spec QUALITY-LOOPS-014
    it "rejects missing, errored, empty and contradictory reports" do
      expect(described_class.scoring_rejection(nil)).to eq("produced no valid mutant results")
      expect(described_class.scoring_rejection({ total_mutations: 3, killed_mutations: 2, errored: 1 }))
        .to eq("reported execution errors")
      expect(described_class.scoring_rejection({ total_mutations: 0, killed_mutations: 0, errored: 0 }))
        .to eq("reported zero total mutations")
      expect(described_class.scoring_rejection({ total_mutations: 3, killed_mutations: 3, errored: 0 }, exit_code: 1))
        .to eq("reported no survivors with a failing exit code")
    end

    it "accepts a completed report with survivors" do
      expect(described_class.scoring_rejection({ total_mutations: 3, killed_mutations: 2, errored: 0 }, exit_code: 1)).to be_nil
      expect(described_class.scoring_rejection({ total_mutations: 3, killed_mutations: 3, errored: 0 })).to be_nil
    end
  end

  describe ".parse" do # @spec QUALITY-LOOPS-014
    it "rejects contradictory survivor lists, malformed counts and unsupported integer sizes" do
      base = { "total_mutations" => 3, "killed" => 3 }
      expect(described_class.parse(base.merge("alive_mutations" => [ {} ]), "report")).to be_nil
      expect(described_class.parse(base.merge("errored" => -1), "report")).to be_nil
      expect(described_class.parse(base.merge("total_mutations" => 10**500), "report")).to be_nil
      expect(described_class.parse(base.merge("killed" => 1.5), "report")).to be_nil
    end
  end

  describe ".with_results_dir" do
    it "preserves quoted environment values as a single literal assignment" do
      command = described_class.with_results_dir('FOO="value with spaces;test" bundle exec mutant run')
      expect(Shellwords.split(command)).to eq([ "FOO=value with spaces;test", "RAILS_ENV=test",
        "bundle", "exec", "mutant", "run", "--results-dir", ".mutant/results" ])
    end

    it "appends --results-dir when absent" do
      result = described_class.with_results_dir("bundle exec mutant run --use rspec")

      expect(result).to eq("RAILS_ENV=test bundle exec mutant run --use rspec --results-dir .mutant/results")
    end

    it "strips existing space-separated --results-dir and replaces with canonical path" do
      result = described_class.with_results_dir("bundle exec mutant run --results-dir /custom/path --use rspec")

      expect(result).to eq("RAILS_ENV=test bundle exec mutant run --use rspec --results-dir .mutant/results")
    end

    it "strips existing equals-separated --results-dir and replaces with canonical path" do
      result = described_class.with_results_dir("bundle exec mutant run --results-dir=/custom/path --use rspec")

      expect(result).to eq("RAILS_ENV=test bundle exec mutant run --use rspec --results-dir .mutant/results")
    end

    it "strips dangling --results-dir at end of command and replaces with canonical path" do
      result = described_class.with_results_dir("bundle exec mutant run --use rspec --results-dir")

      expect(result).to eq("RAILS_ENV=test bundle exec mutant run --use rspec --results-dir .mutant/results")
    end

    it "preserves existing environment prefixes and adds RAILS_ENV=test when absent" do
      result = described_class.with_results_dir("FOO=1 bundle exec mutant run --use rspec")

      expect(result).to eq("FOO=1 RAILS_ENV=test bundle exec mutant run --use rspec --results-dir .mutant/results")
    end

    it "keeps an explicit RAILS_ENV unchanged" do
      result = described_class.with_results_dir("RAILS_ENV=development bundle exec mutant run --use rspec")

      expect(result).to eq("RAILS_ENV=development bundle exec mutant run --use rspec --results-dir .mutant/results")
    end

    it "returns blank string unchanged" do
      expect(described_class.with_results_dir("")).to eq("")
    end

    it "returns nil unchanged" do
      expect(described_class.with_results_dir(nil)).to be_nil
    end
  end

  describe ".read" do
    it "returns nil when the results directory is absent" do
      Dir.mktmpdir("mutant-reader") do |worktree_path|
        expect(described_class.read(worktree_path)).to be_nil
      end
    end

    it "returns nil when the results directory is empty" do
      Dir.mktmpdir("mutant-reader") do |worktree_path|
        FileUtils.mkdir_p(File.join(worktree_path, ".mutant/results"))

        expect(described_class.read(worktree_path)).to be_nil
      end
    end

    it "extracts counts from the latest results file using the 'killed' key" do
      worktree_path = Rails.root.join("spec/fixtures/files/mutant/worktree_with_results")

      expect(described_class.read(worktree_path)).to include(
        total_mutations: 20,
        killed_mutations: 19
      )
    end

    it "falls back to 'killed_mutations' when 'killed' is absent" do
      Dir.mktmpdir("mutant-reader") do |worktree_path|
        results_dir = File.join(worktree_path, ".mutant/results")
        FileUtils.mkdir_p(results_dir)
        File.write(File.join(results_dir, "run.yml"), <<~YAML)
          total_mutations: 10
          killed_mutations: 8
        YAML

        expect(described_class.read(worktree_path)).to include(
          total_mutations: 10,
          killed_mutations: 8
        )
      end
    end

    it "returns nil when the file lacks required fields" do
      Dir.mktmpdir("mutant-reader") do |worktree_path|
        results_dir = File.join(worktree_path, ".mutant/results")
        FileUtils.mkdir_p(results_dir)
        File.write(File.join(results_dir, "run.yml"), "alive_mutations: []\n")

        expect(described_class.read(worktree_path)).to be_nil
      end
    end
  end
end
