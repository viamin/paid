# frozen_string_literal: true

require "rails_helper"

# @spec PROMPT-ASSEMBLY-014
RSpec.describe AgentRun do
  let(:project) { create(:project, primary_language: "Ruby", allowed_github_usernames: [ "viamin" ]) }
  let(:issue) do
    create(:issue, project: project, title: "Fix login redirect",
           github_number: 42, github_creator_login: "viamin",
           body: "Users are redirected to the wrong page.")
  end
  let(:agent_run) { create(:agent_run, project: project, issue: issue, goal: "create_pr") }

  before do
    allow(Knowledge::ContextBundle::Build).to receive(:call).and_return(
      content: "", sections: [], total_tokens: 0, queries_made: 0
    )
    allow(project).to receive(:github_token).and_return(nil)
  end

  describe "#prompt_for_issue" do
    it "returns a prompt assembled through PromptAssembly" do
      prompt = agent_run.prompt_for_issue

      expect(prompt).to include("Fix login redirect")
      expect(prompt).to include("#42")
      expect(prompt).to include("MUST pass before every commit")
    end

    it "memoizes the assembly result for provenance persistence" do
      agent_run.prompt_for_issue

      expect(agent_run.instance_variable_get(:@prompt_assembly_result)).to be_a(PromptAssembly::Result)
    end

    # @spec FIXING-FORWARD-001
    it "carries one trusted fixing-forward instruction" do
      prompt = agent_run.prompt_for_issue

      expect(prompt.scan(/^# Fixing Forward$/).length).to eq(1)
      expect(prompt.gsub(/\s+/, " ")).to include("Treat an obstacle as work to resolve")
      expect(prompt.gsub(/\s+/, " ")).to include("correct an invocation that points at a stale path")
    end

    it "renders the stored prompt version when one was selected at queue time" do
      prompt_record = Prompt.global.find_or_create_by!(slug: "coding.issue_implementation") do |prompt|
        prompt.name = "Issue implementation"
        prompt.category = "coding"
        prompt.active = true
      end
      prompt_record.create_version!(
        template: 'Queued template for {{title}} (#{{issue_number}})' \
          "\n\nLint: {{lint_command}}",
        variables: []
      )
      agent_run.update!(prompt_version: prompt_record.current_version)

      prompt = agent_run.prompt_for_issue

      expect(prompt).to include("Queued template for Fix login redirect (#42)")
      expect(prompt).to include("Lint: bundle exec rubocop")
    end
  end

  describe "#effective_prompt provenance persistence" do
    it "persists prompt assembly provenance to external_metadata" do
      agent_run.effective_prompt

      agent_run.reload
      provenance = agent_run.external_metadata["issue_prompt_assembly"]
      expect(provenance).to be_present
      expect(provenance["digest"]).to match(/\A[0-9a-f]{64}\z/)
      expect(provenance["prompt_digest"]).to match(/\A[0-9a-f]{64}\z/)
      expect(provenance["profile_fingerprint"]).to match(/\A[0-9a-f]{64}\z/)
      expect(provenance["budget_decisions"]).to be_an(Array)
      expect(provenance["sections"]).to be_an(Array)
    end

    it "records included and skipped sections in the provenance" do
      agent_run.effective_prompt

      agent_run.reload
      sections = agent_run.external_metadata["issue_prompt_assembly"]["sections"]
      keys = sections.map { |s| s["key"] }
      expect(keys).to include("issue_task", "safety_rules")
    end
  end

  describe "#effective_prompt with a custom prompt" do
    it "rebuilds a code-scanning custom prompt around refreshed evidence" do
      # @spec GITHUB-SYNC-019
      alert_number = 1666
      issue.update!(source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE, github_issue_id: Issue::SYNTHETIC_CODE_SCANNING_ID_OFFSET + alert_number)
      agent_run.update!(custom_prompt: "Use the refreshed scanner evidence.")
      github_client = instance_double(GithubClient)
      github_token = instance_double(GithubToken, client: github_client)
      allow(project).to receive(:github_token).and_return(github_token)
      allow(github_client).to receive_messages(
        issue_comments: [],
        code_scanning_alert: {
          number: alert_number, state: "open", target_ref: "refs/heads/#{project.default_branch}",
          ref: "refs/heads/#{project.default_branch}", commit_sha: "a" * 40,
          tool_name: "CodeQL", analysis_key: "codeql/ruby",
          location: { path: "app/controllers/runners_controller.rb", start_line: 1 },
          source_read_verified: true
        }
      )

      prompt = agent_run.effective_prompt

      expect(prompt).to include("code-scanning-alert-1666", "Supplementary run instructions", "Use the refreshed scanner evidence.")
    end

    it "stops a code-scanning run when its refreshed alert is resolved" do
      # @spec GITHUB-SYNC-015
      alert_number = 1667
      issue.update!(
        source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE,
        github_issue_id: Issue::SYNTHETIC_CODE_SCANNING_ID_OFFSET + alert_number
      )
      agent_run.update!(custom_prompt: "Fix the reported alert")
      github_client = instance_double(GithubClient)
      github_token = instance_double(GithubToken, client: github_client)
      allow(project).to receive(:github_token).and_return(github_token)
      allow(github_client).to receive(:code_scanning_alert)
        .with(project.full_name, alert_number, default_branch: project.default_branch)
        .and_return(number: alert_number, state: "dismissed")

      expect {
        agent_run.effective_prompt
      }.to raise_error(PromptAssembly::BuildIssuePrompt::AlertResolvedError, /no longer open/)

      expect(issue.reload.github_state).to eq("closed")
    end

    it "stops a code-scanning run on an App-auth project (no PAT) when its refreshed alert is resolved" do
      # @spec GITHUB-SYNC-015
      alert_number = 1668
      issue.update!(
        source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE,
        github_issue_id: Issue::SYNTHETIC_CODE_SCANNING_ID_OFFSET + alert_number
      )
      agent_run.update!(custom_prompt: "Fix the reported alert")
      github_client = instance_double(GithubClient)
      allow(project).to receive_messages(github_token: nil, client: github_client)
      allow(github_client).to receive(:code_scanning_alert)
        .with(project.full_name, alert_number, default_branch: project.default_branch)
        .and_return(number: alert_number, state: "dismissed")

      expect {
        agent_run.effective_prompt
      }.to raise_error(PromptAssembly::BuildIssuePrompt::AlertResolvedError, /no longer open/)

      expect(issue.reload.github_state).to eq("closed")
    end
  end

  describe "#effective_prompt marketplace dedup" do
    before do
      marketplace_entry = create(:marketplace_entry, account: project.account)
      version = marketplace_entry.create_version!(
        canonical_artifact: { "content" => "Run tests first." },
        renderers: {
          "claude" => {
            "attachment_strategy" => "prompt_append",
            "provider_format" => "claude",
            "payload" => { "content" => "Run tests first." }
          }
        }
      )
      create(:agent_run_marketplace_entry,
             agent_run: agent_run,
             marketplace_entry: marketplace_entry,
             marketplace_entry_version: version,
             attachment_source: "manual",
             rendered_format: "claude",
             rendered_payload: version.renderers["claude"])
    end

    it "includes marketplace content in the effective prompt" do
      prompt = agent_run.effective_prompt

      expect(prompt).to include("Marketplace Attachments")
      expect(prompt).to include("Run tests first.")
    end

    it "does not double-inject marketplace content" do
      prompt = agent_run.effective_prompt

      occurrences = prompt.scan("Marketplace Attachments").length
      expect(occurrences).to eq(1)
    end

    it "reports marketplace as handled by the assembly" do
      agent_run.effective_prompt

      expect(agent_run.prompt_assembly_marketplace_handled?).to be true
    end
  end

  describe "#effective_prompt without marketplace" do
    it "still produces a valid prompt" do
      prompt = agent_run.effective_prompt

      expect(prompt).to include("Fix login redirect")
      expect(prompt).to include("MUST pass before every commit")
    end

    it "persists provenance" do
      agent_run.effective_prompt

      agent_run.reload
      expect(agent_run.external_metadata["issue_prompt_assembly"]).to be_present
    end
  end

  describe "#effective_prompt for a report-only assessment" do
    let(:assessment_run) { create(:agent_run, project: project, issue: issue, goal: "analyze_issue") }

    # @spec FIXING-FORWARD-002
    it "carries one report-only fixing-forward instruction" do
      prompt = assessment_run.effective_prompt

      expect(prompt.scan(/^# Fixing Forward$/).length).to eq(1)
      expect(prompt.gsub(/\s+/, " ")).to include("This run is report-only")
      expect(prompt.gsub(/\s+/, " ")).to include("Report the missing evidence and recommend how to obtain it")
      expect(prompt.gsub(/\s+/, " ")).to include("A missing prerequisite is never permission to write")
    end
  end

  describe "#effective_prompt with a manual custom_prompt" do
    let(:custom_only_run) { create(:agent_run, project: project, issue: nil, custom_prompt: "Run a one-off cleanup task") }

    # @spec PROMPT-ASSEMBLY-019
    it "preserves the custom task text verbatim" do
      prompt = custom_only_run.effective_prompt

      expect(prompt).to include("Run a one-off cleanup task")
    end

    # @spec PROMPT-ASSEMBLY-019
    it "wraps the custom task text with the mandatory safety rules" do
      prompt = custom_only_run.effective_prompt

      expect(prompt).to include("MUST pass before every commit")
      expect(prompt).to include("Never use `--no-verify`")
      expect(prompt).to include("Fix forward")
    end

    # @spec PROMPT-ASSEMBLY-021
    it "includes the service environment section for issue-less create_pr runs" do
      prompt = custom_only_run.effective_prompt

      expect(prompt).to include("Service Environment").or include("Available Services").or include("Environment Constraints")
    end

    # @spec PROMPT-ASSEMBLY-020
    it "includes TDD boundaries when the run is TDD-governed" do
      tdd_run = create(:agent_run, project: project, issue: nil, custom_prompt: "Write tests for X", tdd_phase: "test_writing")

      prompt = tdd_run.effective_prompt

      expect(prompt).to include("TDD Boundaries — test-writing run")
    end

    it "persists test-writing phase guidance with its final execution prompt provenance" do # @spec PROMPT-ASSEMBLY-023
      tdd_run = create(:agent_run, project: project, issue: nil, custom_prompt: "Write tests for X", tdd_phase: "test_writing")

      prompt = tdd_run.effective_prompt

      expect(prompt).to include("does not unlock implementation within this run")
      section = tdd_run.reload.prompt_assembly_provenance["sections"].find { |entry| entry["key"] == "tdd_boundaries" }
      expect(section).to include("required" => true, "inclusion_reason" => "TDD phase guidance and write-boundary contract")
    end

    # @spec PROMPT-ASSEMBLY-022
    it "persists provenance with the custom task and mandatory sections" do
      custom_only_run.effective_prompt

      custom_only_run.reload
      provenance = custom_only_run.prompt_assembly_provenance
      expect(provenance).to be_present
      expect(provenance["sections"].map { |s| s["key"] }).to include("task_custom", "safety_rules", "service_environment")
    end

    it "keeps the mandatory safety rules even when a profile disables them" do
      profile = PromptAssembly::Profile.new(disabled_sections: [ :safety_rules ])
      allow(PromptAssembly::ProfileResolution).to receive(:resolve).and_return(profile)

      prompt = custom_only_run.effective_prompt

      expect(prompt).to include("MUST pass before every commit")
    end
  end

  describe "#effective_prompt with a materialized prompt version" do
    # @spec PROMPT-ASSEMBLY-019
    it "preserves the rendered PromptVersion text and wraps it with mandatory sections" do
      prompt_record = Prompt.global.find_or_create_by!(slug: "coding.issue_implementation") do |prompt|
        prompt.name = "Issue implementation"
        prompt.category = "coding"
        prompt.active = true
      end
      prompt_record.create_version!(
        template: "Queued template body for {{title}}",
        variables: []
      )
      materialized_run = create(
        :agent_run, project: project, issue: nil, custom_prompt: "Materialized task",
        prompt_version: prompt_record.current_version
      )

      prompt = materialized_run.effective_prompt

      expect(prompt).to include("Materialized task")
      expect(prompt).to include("MUST pass before every commit")
    end
  end
end
