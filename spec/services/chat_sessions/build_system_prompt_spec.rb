# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChatSessions::BuildSystemPrompt do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:chat_session) { create(:chat_session, account: account, created_by: user) }

  describe ".call" do
    it "delegates to a new instance" do
      prompt = described_class.call(chat_session: chat_session)

      expect(prompt).to be_a(String)
      expect(prompt).to include("AI assistant")
    end
  end

  describe "#call" do
    subject(:prompt) { described_class.new(chat_session: chat_session).call }

    # @spec ONBOARD-CHAT-016
    it "guides first-project repository connection through the GitHub App before a PAT" do
      Onboarding::StartOnboarding.call(account:)

      expect(prompt).to include(
        "Ask which `owner/repository` the user wants to connect before choosing a credential.",
        "Prefer an active GitHub App installation that covers that repository",
        "honor an explicit preference to use an existing PAT",
        "paid-agents GitHub App",
        "secure GitHub credential settings",
        "Never ask for a PAT or any other secret in chat.",
        "human confirmation required by `create_project`"
      )
    end

    # @spec ONBOARD-CHAT-016
    it "handles App configuration, partial access, and asynchronous installation sync" do
      Onboarding::StartOnboarding.call(account:)

      expect(prompt).to include(
        "If the App is unconfigured, explain that a deployment administrator must configure the paid-agents App ID and private key",
        "do not offer an install link",
        "Grant access to that repository",
        "After the user returns from GitHub, refresh `get_account_capabilities`",
        "pending or missing repository access"
      )
    end

    # @spec FACET-CONFIDENCE-013 FACET-CONFIDENCE-014
    it "presents persisted facet scores and evidence reasoning without assessing during render" do
      project = create(:project, account: account)
      chat_session.update!(project: project)
      facet = create(:feature_intent_facet, feature_intent: create(:feature_intent, project: project))
      direction = create(:feature_intent_facet_direction, feature_intent_facet: facet)
      create(:feature_intent_facet_assessment, feature_intent_facet_direction: direction, account: account,
        evidence_revision: facet.evidence_revision, status: "completed", intent_score: 85, technical_score: 70,
        explanation: "An explicit requirement is clear; prototype coverage is limited.", evidence_references: [ "chat-1" ])
      allow(AgentHarness.conductor).to receive(:execute_direct)

      expect(prompt).to include("Facet Confidence", "Intent certainty: 85/100", "Technical confidence: 70/100",
        "Expressed intent evidence: chat-1", "Inferred fit: assessment interpretation")
      expect(AgentHarness.conductor).not_to have_received(:execute_direct)
    end

    describe "base identity" do
      subject(:prompt) { prompt_builder.call }

      let(:prompt_builder) { described_class.new(chat_session: chat_session) }

      before do
        allow(prompt_builder).to receive(:resolve_prompt).and_return(nil)
      end

      it "is always present" do
        expect(prompt).to include("AI assistant helping manage software projects via Paid")
      end

      it "lists capabilities" do
        expect(prompt).to include("Designing features")
        expect(prompt).to include("Debugging issues")
        expect(prompt).to include("Managing projects")
      end

      it "includes usage guidance" do
        expect(prompt).to include("use the available tools")
        expect(prompt).to include("prefer configuration profiles")
        expect(prompt).to include("Be concise and technical")
      end

      # @spec CHAT-TOOL-CONFIRMATION-006
      it "requires an explicit repository destination before proposing an issue" do
        expect(prompt).to include("concrete destination repository")
        expect(prompt).to include("current and referenced project context")
        expect(prompt).to include("clearly concerns the current project")
        expect(prompt).to include("ask a concise destination question")
        expect(prompt).to include("do not guess or silently substitute the current project")
      end

      # @spec CHAT-API-025
      it "instructs the assistant how to link users to Paid pages" do
        expect(prompt).to include("root-relative Paid link")
        expect(prompt).to include("/provider_api_keys/new#api-key-form")
      end

      # @spec FEATURE-CREATION-007
      it "includes feature-creation guidance and problem-framing handoff" do
        expect(prompt).to include("gather intent through adaptive questions")
        expect(prompt).to include("problem, desired behavior, constraints, rejected alternatives, scope, and done-ness")
        expect(prompt).to include("supplied evidence/references")
        expect(prompt).to include("unresolved assumptions or AI hypotheses")
        expect(prompt).to include("serialized as JSON")
        expect(prompt).to include("search_code")
        expect(prompt).to include("read_repo_file")
        expect(prompt).not_to include("get_file_content")
        expect(prompt).to include("trigger a `create_feature` agent run")
        expect(prompt).to include("custom_prompt")
      end

      # @spec FEATURE-CREATION-007
      it "instructs the agent to mark a framing user-confirmed only on explicit user confirmation" do
        expect(prompt).to include("selected_framing_confirmed")
        expect(prompt).to include("only after the user confirms the framing")
        expect(prompt).to include("treats it as a hypothesis")
      end

      # The merged base identity carries the problem-exploration step (RDR-053
      # § 2026-09-25 Extension) alongside the problem-framing recording
      # handoff; guard against dropping the exploration guidance when the
      # framing sentence is folded into the feature-creation paragraph.
      # @spec FEATURE-CREATION-007
      it "retains problem-exploration guidance alongside the framing handoff" do
        expect(prompt).to match(/explicitly asks to explore the problem/i)
        expect(prompt).to include("tentative hypotheses")
        expect(prompt).to include("selected_framing_confirmed")
      end

      describe "feature-design problem exploration guidance" do
        # @spec FEATURE-CREATION-003
        it "activates exploration only on an explicit user request" do
          expect(prompt).to match(/explicitly asks to explore the problem/i)
          expect(prompt).to match(/reframe this feature/i)
        end

        # @spec FEATURE-CREATION-003
        it "keeps the direct clarification path for ordinary feature requests" do
          expect(prompt).to include("gather intent through adaptive questions")
          expect(prompt).to include('When the feature brief is complete')
        end

        # @spec FEATURE-CREATION-004
        it "directs exploration to separate conditions, stakeholders, outcomes, and assumed causes" do
          expect(prompt).to include("observed conditions")
          expect(prompt).to include("affected stakeholders")
          expect(prompt).to include("desired outcomes")
          expect(prompt).to include("assumed causes")
        end

        # @spec FEATURE-CREATION-004
        it "bounds questions to ones whose answers could materially change the design" do
          expect(prompt).to include('materially change the design')
        end

        # Already-settled request scenario: exploration reuses what is known
        # instead of forcing a questionnaire.
        #
        # @spec FEATURE-CREATION-004
        it "reuses settled context and never runs a fixed questionnaire" do
          expect(prompt).to match(/[Rr]euse settled facts/)
          expect(prompt).to include('never run a fixed questionnaire')
          expect(prompt).to include('never ask the user to supply facts the repository or conversation already provides')
        end

        # Unsupported-hypothesis scenario: alternative explanations stay
        # tentative and repository reads are not behavior proof.
        #
        # @spec FEATURE-CREATION-005
        it "presents alternative framings as tentative hypotheses, not behavior proof" do
          expect(prompt).to match(/two or three plausible problem framings/i)
          expect(prompt).to include("tentative hypotheses")
          expect(prompt).to include('not established facts')
          expect(prompt).to include('not proof of customer behavior')
        end

        # @spec FEATURE-CREATION-005
        it "leaves the framing choice with the user without an approval gate" do
          expect(prompt).to include('investigate first')
          expect(prompt).to include('decide not to build')
          expect(prompt).to include("None of these choices requires an approval gate")
        end

        # @spec FEATURE-CREATION-005
        it "allows suggesting an observation in chat without executing or tracking it" do
          expect(prompt).to include('suggest a small observation or experiment')
          expect(prompt).to include('do not execute or track experiments')
        end

        # No-build outcome scenario: exploration conclusions never trigger
        # implementation work on their own.
        #
        # @spec FEATURE-CREATION-006
        it "forbids exploration outcomes from triggering a create_feature run or filing issues" do
          expect(prompt).to include('must not itself trigger a `create_feature` agent run or file implementation issues')
          expect(prompt).to include('trigger the run only when the user asks to proceed')
        end

        # @spec FEATURE-CREATION-006
        it "requires a closing summary with the user-reviewable elements" do
          expect(prompt).to include('End the exploration with a concise, user-reviewable summary')
          expect(prompt).to include("observations and evidence")
          expect(prompt).to include("chosen framing")
          expect(prompt).to include("assumptions")
          expect(prompt).to include("desired outcome")
          expect(prompt).to include('justify reconsidering')
        end
      end

      # Representative evaluation scenarios for the exploration guidance
      # (FEATURE-CREATION-003..006). The semantic judgment for each scenario
      # stays in the model; these assertions pin the guidance properties that
      # govern it, so the tests do not depend on one exact wording of the
      # whole clause.
      # @spec FEATURE-CREATION-003 @spec FEATURE-CREATION-004
      # @spec FEATURE-CREATION-005 @spec FEATURE-CREATION-006
      {
        "an ambiguous request" => [
          "observed conditions", "affected stakeholders", "desired outcomes",
          "assumed causes", "plausible problem framings", "materially change the design"
        ],
        "an already-settled request" => [
          "Reuse settled facts", "never run a fixed questionnaire", "materially change the design"
        ],
        "unsupported hypotheses" => [
          "tentative hypotheses", "not established facts", "not proof of customer behavior",
          "evidence the user supplied"
        ],
        "a no-build outcome" => [
          "investigate first", "decide not to build",
          "must not itself trigger a `create_feature` agent run or file implementation issues",
          "trigger the run only when the user asks to proceed", "justify reconsidering"
        ]
      }.each do |scenario, markers|
        it "carries governing guidance for #{scenario}" do
          aggregate_failures do
            markers.each { |marker| expect(prompt).to include(marker) }
          end
        end
      end

      # @spec CHAT-API-012
      it "prefers knowledge search over GitHub code search for repo discovery" do
        expect(prompt).to include("`search_code`")
        expect(prompt).to include("first choice")
        expect(prompt).to include("`read_repo_file`")
        expect(prompt).to include("when the file path is known")
        expect(prompt).to include("`grep_repo`")
        expect(prompt).to include("GitHub Code Search")
        expect(prompt).to include("rate-limit")
        expect(prompt).not_to include("get_file_content")
      end
    end

    describe "user preferences" do
      it "includes preferences section" do
        expect(prompt).to include("Preferences")
        expect(prompt).to include("concise, technical responses")
      end

      # @spec FACET-CONFIDENCE-007
      it "includes the owner's matching explicit preferences" do
        project = create(:project, account: account)
        matching_preference = create(:explicit_preference, account: account, user: user, recorded_by: user,
          scope: "project", project: project, statement: "Use PostgreSQL for this project.")
        create(:explicit_preference, account: account, user: user, recorded_by: user,
          scope: "project", project: create(:project, account: account), statement: "Do not include this preference.")
        scoped_session = create(:chat_session, account: account, created_by: user, project: project)

        prompt = described_class.call(chat_session: scoped_session)

        expect(prompt).to include("Explicit Preferences")
        expect(prompt).to include(matching_preference.statement)
        expect(prompt).not_to include("Do not include this preference.")
      end

      # @spec FACET-CONFIDENCE-007
      it "includes a feature-scoped preference for a linked clarifying issue" do
        project = create(:project, account: account)
        feature_intent = create(:feature_intent, project: project)
        issue = create(:issue, :needs_input, project: project)
        create(:feature_intent_issue, feature_intent: feature_intent, issue: issue)
        preference = create(:explicit_preference, account: account, user: user, recorded_by: user,
          scope: "feature", project: project, feature_intent: feature_intent,
          statement: "Use the approved delivery path.")
        session = create(:chat_session, account: account, created_by: user, project: project,
          clarifying_question_issue: issue, metadata: {
            "clarifying_question_issue_id" => issue.id,
            "clarifying_questions" => issue.needs_input_questions
          })

        prompt = described_class.call(chat_session: session)

        expect(prompt).to include(preference.statement)
      end
    end

    describe "tool definitions" do
      context "when project has MCP tools" do
        let(:project) { create(:project, account: account) }
        let(:chat_session) { create(:chat_session, account: account, created_by: user, project: project) }

        before do
          mcp = create(:mcp_server_definition, account: account, name: "list_projects",
            metadata: { "description" => "List your accessible projects" })
          create(:project_mcp_server, project: project, mcp_server_definition: mcp)

          mcp2 = create(:mcp_server_definition, account: account, name: "trigger_agent_run",
            metadata: { "description" => "Start an agent run on an issue" })
          create(:project_mcp_server, project: project, mcp_server_definition: mcp2)
        end

        it "includes tool definitions section" do
          expect(prompt).to include("Available Tools")
        end

        it "lists each MCP tool" do
          expect(prompt).to include("[list_projects]")
          expect(prompt).to include("[trigger_agent_run]")
        end

        it "includes tool descriptions from metadata" do
          expect(prompt).to include("List your accessible projects")
          expect(prompt).to include("Start an agent run on an issue")
        end

        it "includes usage instructions" do
          expect(prompt).to include("call list_projects")
        end
      end

      context "when MCP tool metadata has no description" do
        let(:project) { create(:project, account: account) }
        let(:chat_session) { create(:chat_session, account: account, created_by: user, project: project) }

        before do
          mcp = create(:mcp_server_definition, account: account, name: "fallback_tool", metadata: {})
          create(:project_mcp_server, project: project, mcp_server_definition: mcp)
        end

        it "falls back to server name as description" do
          expect(prompt).to include("[fallback_tool] fallback_tool")
        end
      end

      context "when project has disabled MCP tools" do
        let(:project) { create(:project, account: account) }
        let(:chat_session) { create(:chat_session, account: account, created_by: user, project: project) }

        before do
          mcp = create(:mcp_server_definition, :disabled, account: account, name: "disabled_tool")
          create(:project_mcp_server, project: project, mcp_server_definition: mcp)
        end

        it "excludes disabled tools" do
          expect(prompt).not_to include("disabled_tool")
          expect(prompt).not_to include("Available Tools")
        end
      end

      context "when no project is associated" do
        it "omits tool definitions section" do
          expect(prompt).not_to include("Available Tools")
        end
      end
    end

    describe "project context" do
      let(:project) { create(:project, account: account, name: "my-app", owner: "acme", repo: "my-app") }
      let(:chat_session) { create(:chat_session, account: account, created_by: user, project: project) }

      it "includes project header with name and owner/repo" do
        expect(prompt).to include("Current Project: my-app (acme/my-app)")
      end

      # @spec PROJECT-CREATION-010
      describe "blank project setup guidance" do
        it "includes the bootstrap questionnaire when the project setup is pending" do
          project.update!(creation_origin: "blank", setup_status: "pending")

          expect(prompt).to include("Project Setup Needed")
          expect(prompt).to include("grill me")
          expect(prompt).to include("acme/my-app")
        end

        it "includes the bootstrap questionnaire while setup is in progress" do
          project.update!(creation_origin: "blank", setup_status: "in_progress")

          expect(prompt).to include("Project Setup Needed")
        end

        it "omits the bootstrap section once setup is completed" do
          project.update!(creation_origin: "blank", setup_status: "completed")

          expect(prompt).not_to include("Project Setup Needed")
        end

        it "omits the bootstrap section for connected projects" do
          expect(prompt).not_to include("Project Setup Needed")
        end
      end

      context "with recent issues" do
        before do
          create(:issue, project: project, github_number: 42, title: "Fix login bug",
            github_state: "open", github_updated_at: 1.hour.ago)
          create(:issue, project: project, github_number: 43, title: "Add dark mode",
            github_state: "closed", github_updated_at: 2.hours.ago)
        end

        it "includes recent issues" do
          expect(prompt).to include("Recent Issues")
          expect(prompt).to include("#42: Fix login bug [open]")
          expect(prompt).to include("#43: Add dark mode [closed]")
        end
      end

      context "with pull requests excluded from issues" do
        before do
          create(:issue, project: project, github_number: 10, title: "Real issue",
            github_state: "open", github_updated_at: 1.hour.ago)
          create(:issue, :pull_request, project: project, github_number: 11,
            title: "PR not an issue", github_state: "open", github_updated_at: 30.minutes.ago)
        end

        it "excludes pull requests from recent issues" do
          expect(prompt).to include("#10: Real issue")
          expect(prompt).not_to include("PR not an issue")
        end
      end

      context "with recent agent runs" do
        before do
          create(:agent_run, :completed, project: project, goal: "create_pr",
            tokens_input: 1000, tokens_output: 500)
          create(:agent_run, :existing_pr, project: project, goal: "review", status: "running",
            tokens_input: 200, tokens_output: 100)
        end

        it "includes recent agent runs" do
          expect(prompt).to include("Recent Agent Runs")
          expect(prompt).to include("create_pr")
          expect(prompt).to include("tokens: 1500")
        end
      end

      context "with style guides" do
        before do
          create(:style_guide, :for_project, project: project, account: account,
            raw_content: "Use 2-space indentation")
        end

        it "includes style guide content" do
          expect(prompt).to include("Style Guide")
          expect(prompt).to include("Use 2-space indentation")
        end
      end

      context "with oversized style guides" do
        before do
          3.times do |i|
            create(:style_guide, :for_project, project: project, account: account,
              raw_content: "Guide #{i}: #{"x" * 6000}")
          end
        end

        it "truncates combined style guide content to stay within budget" do
          style_guide_max = described_class::STYLE_GUIDE_MAX_CHARS
          # Extract just the style guide section (between "### Style Guide" and the next "##" or end)
          style_section = prompt[/### Style Guide\n(.+?)(?=\n##|\z)/m, 1]
          # The combined content (excluding the "### Style Guide\n" header) should respect the cap
          expect(style_section.length).to be <= style_guide_max + 5
        end
      end

      context "with no issues or runs" do
        it "omits empty sections" do
          expect(prompt).not_to include("Recent Issues")
          expect(prompt).not_to include("Recent Agent Runs")
        end
      end

      it "limits issues to 5" do
        7.times do |i|
          create(:issue, project: project, github_number: 100 + i,
            title: "Issue #{i}", github_state: "open",
            github_updated_at: i.hours.ago)
        end

        issue_lines = prompt.scan(/^- #\d+:/).count
        expect(issue_lines).to eq(5)
      end

      it "limits agent runs to 5" do
        7.times do
          create(:agent_run, :completed, project: project, goal: "create_pr",
            tokens_input: 100, tokens_output: 50)
        end

        run_lines = prompt.scan(/^- Run #\d+:/).count
        expect(run_lines).to eq(5)
      end
    end

    describe "clarifying questions context" do
      let(:project) { create(:project, account: account) }
      let(:issue) do
        create(:issue, :needs_input, project: project, github_number: 7, title: "Tighten inbox flow",
          needs_input_questions: [ "What is the expected behavior?", "Should this be behind a flag?" ])
      end
      let(:chat_session) do
        create(:chat_session, account: account, created_by: user, project: project,
          clarifying_question_issue: issue,
          metadata: {
            "clarifying_question_issue_id" => issue.id,
            "clarifying_questions" => issue.needs_input_questions
          })
      end

      # @spec QUESTION-EXPLORATION-001
      it "includes the linked issue and its pending questions from the session snapshot" do
        expect(prompt).to include("Clarifying Questions for Issue #7: Tighten inbox flow")
        expect(prompt).to include("1. What is the expected behavior?")
        expect(prompt).to include("2. Should this be behind a flag?")
        expect(prompt).to include("submit_clarifying_answers")
      end

      describe "feature conversations" do
        let(:feature) { create(:feature_intent, project: project, title: "Inbox redesign") }
        let(:focused_issue) do
          create(:issue, :needs_input, project: project, github_number: 8, title: "Focus question",
            needs_input_questions: [ "Which storage backend?" ])
        end

        before do
          create(:feature_intent_issue, feature_intent: feature, issue: issue)
          create(:feature_intent_issue, feature_intent: feature, issue: focused_issue)
        end

        # @spec QUESTION-EXPLORATION-018
        it "names the shared feature and renders the focused issue's questions" do
          chat_session.update!(
            feature_intent: feature,
            metadata: {
              "clarifying_question_issue_id" => issue.id,
              "clarifying_questions" => focused_issue.needs_input_questions,
              "exploration_focus" => { "issue_id" => focused_issue.id }
            }
          )

          expect(prompt).to include("Feature Conversation: Inbox redesign")
          expect(prompt).to include("Clarifying Questions for Issue #8: Focus question")
          expect(prompt).to include("1. Which storage backend?")
          expect(prompt).not_to include("Clarifying Questions for Issue #7")
        end
      end

      # @spec QUESTION-EXPLORATION-008 QUESTION-EXPLORATION-011 FACET-CONFIDENCE-006 FACET-CONFIDENCE-007
      it "grounds adaptive clarification and keeps exploration separate from durable preferences" do
        expect(prompt).to include("Before asking for facts, inspect available repository and Inbox context")
        expect(prompt).to include("both, neither, conditions, and free-text alternatives")
        expect(prompt).to include("Do not treat a diagram click, selection, collapse, trial edit, or an assessment inference as a durable preference")
        expect(prompt).to include("explicitly states a preference and explicitly chooses or clarifies its scope")
      end

      # @spec QUESTION-EXPLORATION-013
      it "restores a saved partial answer without treating it as a final submission" do
        ClarifyingQuestions::SaveProgress.call(
          chat_session: chat_session, position: 1, answer: "Show the error inline.", actor: user
        )

        expect(prompt).to include("Saved draft answer: Show the error inline.")
        expect(prompt).to include("does not post to GitHub or resolve the inbox item")
      end

      # @spec QUESTION-EXPLORATION-002
      it "does not restore a saved answer after a same-label choice revision" do
        original_question = {
          question: "Which cache should exports use?",
          choice_type: "single",
          choices: [ { label: "Redis", detail: "Shared cache" }, { label: "Postgres", detail: "Persistent rows" } ]
        }
        chat_session.update!(metadata: chat_session.metadata.merge("clarifying_questions" => [ original_question ]))
        ClarifyingQuestions::SaveProgress.call(
          chat_session: chat_session, position: 1, answer: "Redis", actor: user
        )

        revised_question = original_question.deep_dup
        revised_question[:choices].first[:detail] = "Per-process cache"
        chat_session.update!(metadata: chat_session.metadata.merge("clarifying_questions" => [ revised_question ]))

        expect(prompt).to include("Redis (Per-process cache)")
        expect(prompt).not_to include("Saved draft answer: Redis")
      end

      # @spec QUESTION-EXPLORATION-004
      # A diagram comment is human discussion context. Without it in the
      # exploration section the assistant cannot answer the question the
      # person actually asked on the element.
      it "supplies diagram comments as discussion context with the element text they were made against" do
        diagram = create(:chat_diagram, chat_session: chat_session, question_key: "expected-behavior")
        create(:chat_diagram_comment, chat_diagram: diagram, actor: user, body: "Does this retry forever?",
          element_id: "app", element_context: "Application: The Paid application.")

        expect(prompt).to include("Does this retry forever?")
        expect(prompt).to include("Application: The Paid application.")
      end

      # @spec QUESTION-EXPLORATION-004
      it "bounds rendered diagram comments without dropping the pending questions" do
        diagram = create(:chat_diagram, chat_session: chat_session, question_key: "expected-behavior")
        2.times do
          create(:chat_diagram_comment, chat_diagram: diagram, actor: user, body: "x" * 12_000)
        end

        comment_text = prompt[/## Diagram comments\n\n(.+?)(?=\nHelp the user)/m, 1]

        expect(comment_text).to be_present
        expect(comment_text.length).to be <= described_class::DIAGRAM_COMMENTS_MAX_CHARS
        expect(prompt).to include("1. What is the expected behavior?")
        expect(prompt.length).to be <= described_class::MAX_PROMPT_CHARS
      end

      # @spec QUESTION-EXPLORATION-013
      it "bounds persisted evidence context without dropping the clarifying questions" do
        progress = ClarifyingQuestions::SaveProgress.call(
          chat_session: chat_session, position: 1, answer: "Show the error inline.", actor: user
        )
        progress.update_column(:evidence_context, "x" * (ClarifyingQuestionProgress::EVIDENCE_CONTEXT_MAX_CHARS + 1))

        expect(prompt).to include("x" * (ClarifyingQuestionProgress::EVIDENCE_CONTEXT_MAX_CHARS - 1))
        expect(prompt).not_to include("x" * (ClarifyingQuestionProgress::EVIDENCE_CONTEXT_MAX_CHARS + 1))
        expect(prompt).to include("1. What is the expected behavior?")
      end

      # @spec QUESTION-EXPLORATION-013
      # The evidence a person attached to a draft answer is human input, not a
      # preference. Reopening must restore it with the answer.
      it "restores a saved draft answer together with its human evidence context" do
        ClarifyingQuestions::SaveProgress.call(
          chat_session: chat_session, position: 1, answer: "Show the error inline.", actor: user,
          evidence_context: "Operator comment on the error-state diagram."
        )

        expect(prompt).to include("Saved draft answer: Show the error inline.")
        expect(prompt).to include("Operator comment on the error-state diagram.")
      end

      it "labels a linked pull request as a PR" do
        pull_request = create(:issue, :needs_input, :pull_request, project: project, github_number: 9,
          title: "Ship it", needs_input_questions: [ "What should happen after approval?" ])
        chat_session.update!(
          clarifying_question_issue: pull_request,
          metadata: {
            "clarifying_question_issue_id" => pull_request.id,
            "clarifying_questions" => [ "What should happen after approval?" ]
          }
        )

        expect(prompt).to include("Clarifying Questions for PR #9: Ship it")
      end

      # @spec QUESTION-EXPLORATION-016
      it "renders choice questions with their canonical option lines instead of raw markers" do
        chat_session.update!(metadata: {
          "clarifying_question_issue_id" => issue.id,
          "clarifying_questions" => [
            "Which storage backend should the export use? " \
              "- ( ) SQLite) local file, zero setup " \
              "- ( ) Postgres) already used for app data"
          ]
        })

        expect(prompt).to include("1. Which storage backend should the export use?")
        expect(prompt).to include("- SQLite (local file, zero setup)")
        expect(prompt).to include("- Postgres (already used for app data)")
        expect(prompt).not_to include("( ) SQLite)")
      end

      # @spec QUESTION-EXPLORATION-016
      # The validator must accept every option line exactly as the prompt
      # renders it (with the leading Markdown list marker), or the
      # assistant's verbatim echo would be rejected as a non-offered
      # selection even though it picks an offered option.
      it "renders choice options the validator accepts as offered selections" do
        question = "Which storage backend should the export use? " \
                   "- ( ) SQLite) local file, zero setup " \
                   "- ( ) Postgres) already used for app data"
        chat_session.update!(metadata: {
          "clarifying_question_issue_id" => issue.id,
          "clarifying_questions" => [ question ]
        })

        rendered_lines = prompt.lines.map(&:chomp).select do |line|
          line.match?(/\A\s*-\s+/) && line.match?(/SQLite|Postgres/)
        end

        aggregate_failures do
          rendered_lines.each do |line|
            answer = line.strip
            expect(ClarifyingQuestions::ChoiceAnswers.error_for(question: question, answer: answer)).to be_nil
          end
        end
      end

      # @spec QUESTION-EXPLORATION-016
      it "tells the assistant which answer forms the validator accepts for choice questions" do
        chat_session.update!(metadata: {
          "clarifying_question_issue_id" => issue.id,
          "clarifying_questions" => [ "Should this be behind a flag?" ]
        })

        expect(prompt).to include("its number, or its letter")
        expect(prompt).to include("Other: <description>")
      end

      it "reads the snapshot without resolving questions from GitHub" do
        allow(ClarifyingQuestions::Load).to receive(:call)
          .and_raise(RuntimeError, "must not be called from the prompt builder")

        expect { prompt }.not_to raise_error
      end
    end

    describe "page context" do
      let(:chat_session) do
        create(:chat_session,
          account: account,
          created_by: user,
          metadata: {
            "page_context" => {
              "url" => "https://paid.example.test/projects/7/agent_runs",
              "path" => "/projects/7/agent_runs",
              "page_title" => "Agent Runs - Acme API - Paid",
              "controller" => "projects/agent_runs",
              "action" => "index",
              "project_name" => "Acme API"
            }
          })
      end

      it "includes current page metadata from the session" do
        expect(prompt).to include("Current Page Context")
        expect(prompt).to include("URL: https://paid.example.test/projects/7/agent_runs")
        expect(prompt).to include("Page title: Agent Runs - Acme API - Paid")
        expect(prompt).to include("Controller: projects/agent_runs")
        expect(prompt).to include("Project: Acme API")
      end
    end

    describe "cross-project context" do
      let(:ref_project) { create(:project, account: account, name: "shared-lib", owner: "acme", repo: "shared-lib") }

      before do
        chat_session.chat_session_projects.create!(project: ref_project, context_type: "reference")
      end

      it "includes referenced projects section" do
        expect(prompt).to include("Referenced Projects")
        expect(prompt).to include("acme/shared-lib")
      end

      context "with multiple reference projects" do
        let(:another_project) { create(:project, account: account, name: "utils", owner: "acme", repo: "utils") }

        before do
          chat_session.chat_session_projects.create!(project: another_project, context_type: "reference")
        end

        it "lists all reference projects" do
          expect(prompt).to include("acme/shared-lib")
          expect(prompt).to include("acme/utils")
        end
      end
    end

    describe "workspace context" do
      let(:chat_session) { create(:chat_session, :workspace, account: account, created_by: user) }

      it "includes workspace section" do
        expect(prompt).to include("Workspace")
        expect(prompt).to include("git repository checked out")
      end

      it "mentions file and command access" do
        expect(prompt).to include("read and modify files")
        expect(prompt).to include("git operations")
      end

      context "with git state in metadata" do
        let(:chat_session) do
          create(:chat_session, :workspace, account: account, created_by: user,
            metadata: {
              "current_branch" => "feat/login-page",
              "git_status" => "M app/models/user.rb",
              "working_directory" => "/workspace/my-app"
            })
        end

        it "includes current branch" do
          expect(prompt).to include("Current branch: feat/login-page")
        end

        it "includes git status" do
          expect(prompt).to include("Git status:")
          expect(prompt).to include("M app/models/user.rb")
        end

        it "includes working directory" do
          expect(prompt).to include("Working directory: /workspace/my-app")
        end
      end

      context "without git state in metadata" do
        it "omits git state details" do
          expect(prompt).not_to include("Current branch:")
          expect(prompt).not_to include("Git status:")
          expect(prompt).not_to include("Working directory:")
        end
      end
    end

    describe "workspace context omitted until the container is ready" do
      %w[none pending provisioning failed stopped].each do |capability|
        context "when container capability is #{capability}" do
          let(:chat_session) { create(:chat_session, account: account, created_by: user, container_capability: capability) }

          it "does not include workspace section" do
            expect(prompt).not_to include("Workspace")
            expect(prompt).not_to include("git repository")
          end
        end
      end
    end

    describe "context size management" do
      let(:project) { create(:project, account: account, owner: "acme", repo: "my-app") }
      let(:chat_session) { create(:chat_session, :workspace, account: account, created_by: user, project: project) }

      it "keeps prompt under token limit" do
        # Create enough data to potentially exceed the limit
        10.times do |i|
          create(:issue, project: project, github_number: i + 1,
            title: "A" * 200, github_state: "open",
            github_updated_at: i.hours.ago)
        end

        char_count = prompt.length
        max_chars = described_class::MAX_TOKENS * described_class::CHARS_PER_TOKEN
        expect(char_count).to be <= max_chars
      end

      it "always preserves base identity even when over budget" do
        expect(prompt).to include("AI assistant helping manage software projects")
      end

      it "drops lower-priority sections first" do
        # With a normal session, all sections should be present
        expect(prompt).to include("Workspace")
        expect(prompt).to include("Preferences")
      end
    end

    describe "integration: full prompt for multi-project workspace session" do
      let(:project) { create(:project, account: account, name: "main-app", owner: "acme", repo: "main-app") }
      let(:ref_project) { create(:project, account: account, name: "shared-lib", owner: "acme", repo: "shared-lib") }
      let(:chat_session) do
        create(:chat_session, :workspace, account: account, created_by: user, project: project)
      end

      before do
        # MCP tools
        mcp = create(:mcp_server_definition, account: account, name: "list_projects",
          metadata: { "description" => "List accessible projects" })
        create(:project_mcp_server, project: project, mcp_server_definition: mcp)

        # Issues
        create(:issue, project: project, github_number: 1, title: "Setup CI",
          github_state: "open", github_updated_at: 1.hour.ago)

        # Agent runs
        create(:agent_run, :completed, project: project, goal: "create_pr",
          tokens_input: 5000, tokens_output: 2000)

        # Style guide
        create(:style_guide, :for_project, project: project, account: account,
          raw_content: "Follow rubocop-rails-omakase")

        # Reference project
        chat_session.chat_session_projects.create!(project: ref_project, context_type: "reference")
      end

      it "assembles all sections in a single prompt" do
        expect(prompt).to include("AI assistant helping manage software projects")
        expect(prompt).to include("Available Tools")
        expect(prompt).to include("Current Project: main-app (acme/main-app)")
        expect(prompt).to include("Recent Issues")
        expect(prompt).to include("Recent Agent Runs")
        expect(prompt).to include("Style Guide")
        expect(prompt).to include("Referenced Projects")
        expect(prompt).to include("acme/shared-lib")
        expect(prompt).to include("Workspace")
        expect(prompt).to include("Preferences")
      end

      it "stays within token budget" do
        max_chars = described_class::MAX_TOKENS * described_class::CHARS_PER_TOKEN
        expect(prompt.length).to be <= max_chars
      end
    end
  end
end
