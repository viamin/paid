# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

RSpec.describe PullRequests::ReviewSurface, :no_db do
  let(:project_class) do
    Class.new do
      def lid_mode; end
    end
  end
  let(:agent_run_class) do
    Class.new do
      def project; end
      def worktree_path; end
      def base_commit_sha; end
      def result_commit_sha; end
      def agent_run_logs; end
    end
  end
  let(:agent_run_logs_class) do
    Class.new do
      def where(...); end
      def order(...); end
      def limit(...); end
      def pluck(...); end
      def pick(...); end
    end
  end
  let(:project) { instance_double(project_class, lid_mode: nil) }
  let(:agent_run) do
    instance_double(
      agent_run_class,
      project: project,
      worktree_path: worktree_path,
      base_commit_sha: "base123",
      result_commit_sha: "head456"
    )
  end
  let(:worktree_path) { Dir.mktmpdir("review-surface") }
  let(:git_status) { instance_double(Process::Status, success?: true) }

  before do
    allow(Open3).to receive(:capture3).and_return([ changed_files_output, "", git_status ])
  end

  after do
    FileUtils.remove_entry(worktree_path) if Dir.exist?(worktree_path)
  end

  context "with an RSpec file" do
    let(:changed_files_output) { "spec/services/projects/import_spec.rb\n" }

    before do
      FileUtils.mkdir_p(File.join(worktree_path, "spec/services/projects"))
      File.write(File.join(worktree_path, "spec/services/projects/import_spec.rb"), <<~RUBY)
        RSpec.describe Projects::Import do
          context "when the repository exists" do
            it "creates a project" do
            end

            it "records the default branch" do
            end
          end

          context "when GitHub rejects the token" do
            it "reports the authentication failure" do
            end
          end
        end
      RUBY
    end

    it "renders a documentation-style RSpec outline" do # @spec TDD-PR-003
      body = described_class.call(body: "## Summary\n\nTest PR", agent_run: agent_run)

      expect(body).to include("## Test Outline")
      expect(body).to include("Projects::Import")
      expect(body).to include("  when the repository exists")
      expect(body).to include("    creates a project")
      expect(body).to include("    records the default branch")
      expect(body).to include("  when GitHub rejects the token")
      expect(body).to include("    reports the authentication failure")
    end
  end

  context "with a non-RSpec test file" do
    let(:changed_files_output) { "test/test_importer.py\n" }

    before do
      FileUtils.mkdir_p(File.join(worktree_path, "test"))
      File.write(File.join(worktree_path, "test/test_importer.py"), <<~PYTHON)
        class TestImporter:
            def test_creates_project(self):
                pass

        def test_rejects_invalid_token():
            pass
      PYTHON
    end

    it "renders the nearest structural fallback outline" do # @spec TDD-PR-004
      body = described_class.call(body: "## Summary\n\nTest PR", agent_run: agent_run)

      expect(body).to include("## Test Outline")
      expect(body).to include("TestImporter")
      expect(body).to include("  creates project")
      expect(body).to include("test_importer.py")
      expect(body).to include("  rejects invalid token")
    end
  end

  context "with a test file under tests/ (plural), e.g. gdUnit4/Godot projects" do
    let(:changed_files_output) { "tests/test_importer.py\n" }

    before do
      FileUtils.mkdir_p(File.join(worktree_path, "tests"))
      File.write(File.join(worktree_path, "tests/test_importer.py"), <<~PYTHON)
        class TestImporter:
            def test_creates_project(self):
                pass
      PYTHON
    end

    it "recognizes the file as a test and renders an outline" do # @spec TDD-PR-004
      body = described_class.call(body: "## Summary\n\nTest PR", agent_run: agent_run)

      expect(body).to include("## Test Outline")
      expect(body).to include("TestImporter")
      expect(body).to include("creates project")
    end
  end

  context "with a Swift test in a nested package" do
    let(:changed_files_output) { "iOS/Tests/AppTests/APIClientTests.swift\n" }

    before do
      FileUtils.mkdir_p(File.join(worktree_path, "iOS/Tests/AppTests"))
      File.write(File.join(worktree_path, "iOS/Tests/AppTests/APIClientTests.swift"), <<~SWIFT)
        final class APIClientTests: XCTestCase {
          func testGeneratedClient() {}
        }
      SWIFT
    end

    it "includes the test in the PR outline" do # @spec TDD-PR-004
      body = described_class.call(body: "## Summary\n\nTest PR", agent_run: agent_run)

      expect(body).to include("## Test Outline")
      expect(body).to include("APIClientTests")
      expect(body).to include("GeneratedClient")
    end
  end

  context "when a follow-up run does not touch any test files" do
    let(:changed_files_output) { "app/services/projects/import.rb\n" }
    let(:existing_body) do
      <<~MARKDOWN
        ## Summary

        Test PR

        ## Test Outline

        ```text
        Projects::Import
          creates a project
        ```
      MARKDOWN
    end

    it "preserves the existing Test Outline section" do # @spec TDD-PR-002
      body = described_class.call(body: existing_body, agent_run: agent_run)

      expect(body).to include("## Test Outline")
      expect(body).to include("Projects::Import")
      expect(body).to include("creates a project")
    end
  end

  context "when the stored worktree path is missing" do
    let(:worktree_path) { "/var/paid/worktrees/project-123" }
    let(:changed_files_output) { "" }

    it "treats the run as having no diff and skips git" do # @spec TDD-PR-002
      body = described_class.call(body: "## Summary\n\nTest PR", agent_run: agent_run)

      expect(body).to eq("## Summary\n\nTest PR")
      expect(Open3).not_to have_received(:capture3)
    end
  end

  context "when git diff fails" do
    let(:changed_files_output) { "" }
    let(:git_status) { instance_double(Process::Status, success?: false) }

    it "suppresses the git failure and leaves the body unchanged" do
      body = described_class.call(body: "## Summary\n\nTest PR", agent_run: agent_run)

      expect(body).to eq("## Summary\n\nTest PR")
    end
  end

  context "when replacing the LID report before another section" do
    let(:project) { instance_double(project_class, lid_mode: "full") }
    let(:changed_files_output) { "" }
    let(:agent_run_logs) { instance_double(agent_run_logs_class) }

    before do
      allow(agent_run).to receive(:agent_run_logs).and_return(agent_run_logs)
      allow(agent_run_logs).to receive_messages(
        where: agent_run_logs,
        order: agent_run_logs,
        limit: agent_run_logs,
        pluck: [],
        pick: nil
      )
    end

    it "preserves the separator before the following section" do # @spec FOCUSED-RUN-008
      existing_body = "## LID Phase Report\n\n- Mode: old\n\n## Delivery closeout\n\n- Delivery: Current"

      body = described_class.call(body: existing_body, agent_run: agent_run)

      expect(body).to include("- Coherence check: Not found in captured agent output.\n\n## Delivery closeout")
    end
  end
end
