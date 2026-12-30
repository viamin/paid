# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChatSession do
  subject(:chat_session) { build(:chat_session) }

  before do
    allow(Turbo::StreamsChannel).to receive(:broadcast_append_to)
    allow(Turbo::StreamsChannel).to receive(:broadcast_prepend_to)
    allow(Turbo::StreamsChannel).to receive(:broadcast_remove_to)
  end

  describe "associations" do
    it { is_expected.to belong_to(:account) }
    it { is_expected.to belong_to(:project).optional }
    it { is_expected.to belong_to(:clarifying_question_issue).class_name("Issue").optional }
    it { is_expected.to belong_to(:feature_intent).optional }
    it { is_expected.to belong_to(:runner).optional }
    it { is_expected.to belong_to(:created_by).class_name("User").optional }
    it { is_expected.to have_many(:messages).class_name("ChatMessage").dependent(:destroy) }
    it { is_expected.to have_many(:token_usages).dependent(:destroy) }
    it { is_expected.to have_many(:chat_session_projects).dependent(:destroy) }
    it { is_expected.to have_many(:projects).through(:chat_session_projects) }

    # @spec QUESTION-EXPLORATION-010
    # Investigations hold a null:false FK onto clarifying_question_progresses,
    # so the session must destroy them before tearing down the progresses.
    it "destroys investigations and question progress without FK violations" do
      investigation = create(:chat_investigation)

      expect { investigation.chat_session.destroy! }
        .to change(ChatInvestigation, :count).by(-1)
        .and change(ClarifyingQuestionProgress, :count).by(-1)
    end
  end

  describe "validations" do
    it { is_expected.to validate_inclusion_of(:status).in_array(described_class::STATUSES) }
    it { is_expected.to validate_inclusion_of(:container_capability).in_array(described_class::CONTAINER_CAPABILITIES) }

    it "validates uniqueness of external_id" do
      create(:chat_session)
      expect(chat_session).to validate_uniqueness_of(:external_id).case_insensitive
    end

    it "rejects a runner from a different account" do
      other_account = create(:account)
      other_user = create(:user, account: other_account)
      other_runner = create(:runner, user: other_user)

      session = build(:chat_session, runner: other_runner)
      expect(session).not_to be_valid
      expect(session.errors[:runner]).to include("must belong to the same account")
    end

    it "rejects a project from a different account" do
      other_account = create(:account)
      other_project = create(:project, account: other_account)

      session = build(:chat_session, project: other_project)
      expect(session).not_to be_valid
      expect(session.errors[:project]).to include("must belong to the same account")
    end

    # @spec QUESTION-EXPLORATION-007
    it "requires a linked clarifying-question issue to belong to the chat project" do
      account = create(:account)
      session_project = create(:project, account: account)
      issue_project = create(:project, account: account)
      session = build(:chat_session, account: account, project: session_project,
        clarifying_question_issue: create(:issue, project: issue_project))

      expect(session).not_to be_valid
      expect(session.errors[:clarifying_question_issue]).to include("must belong to the chat project")
    end

    # @spec QUESTION-EXPLORATION-018
    it "requires a linked feature intent to belong to the chat project" do
      account = create(:account)
      session_project = create(:project, account: account)
      feature = create(:feature_intent, project: create(:project, account: account))
      session = build(:chat_session, account: account, project: session_project, feature_intent: feature)

      expect(session).not_to be_valid
      expect(session.errors[:feature_intent]).to include("must belong to the chat project")
    end
  end

  describe "#onboarding_starter_questions?" do
    # @spec ONBOARD-CHAT-017
    it "uses onboarding metadata and hides questions after a user turn or completed setup" do
      account = create(:account)
      session = create(:chat_session, account:, metadata: { "onboarding" => true }, title: "Renamed welcome chat")

      expect(session).to be_onboarding_starter_questions

      session.messages.create!(role: "user", content: "Hello")
      expect(session.reload).not_to be_onboarding_starter_questions

      session.messages.delete_all
      account.update!(onboarding_completed_at: Time.current)
      expect(session.reload).not_to be_onboarding_starter_questions
    end

    # @spec ONBOARD-CHAT-017
    it "excludes ordinary and archived sessions" do
      ordinary = create(:chat_session)
      archived = create(:chat_session, :archived, metadata: { "onboarding" => true })

      expect(ordinary).not_to be_onboarding_starter_questions
      expect(archived).not_to be_onboarding_starter_questions
    end
  end

  describe "#exploration_issue" do
    let(:account) { create(:account) }
    let(:user) { create(:user, account: account) }
    let(:project) { create(:project, account: account) }
    let(:issue) { create(:issue, project: project) }
    let(:feature) { create(:feature_intent, project: project) }

    before do
      create(:feature_intent_issue, feature_intent: feature, issue: issue)
    end

    it "resolves the linked issue for a standalone conversation" do
      chat = create(:chat_session, account: account, created_by: user, project: project,
        clarifying_question_issue: issue)

      expect(chat.exploration_issue).to eq(issue)
    end

    # @spec QUESTION-EXPLORATION-018
    it "resolves the focused issue of a feature conversation" do
      other_issue = create(:issue, project: project)
      create(:feature_intent_issue, feature_intent: feature, issue: other_issue)
      chat = create(:chat_session, account: account, created_by: user, project: project,
        clarifying_question_issue: issue, feature_intent: feature,
        metadata: {
          "clarifying_question_issue_id" => issue.id,
          "exploration_focus" => { "issue_id" => other_issue.id, "questions" => [ "Q?" ] }
        })

      expect(chat.exploration_issue).to eq(other_issue)
    end

    it "falls back to the linked issue when the focus names an issue outside the feature" do
      stranger_issue = create(:issue, project: project)
      chat = create(:chat_session, account: account, created_by: user, project: project,
        clarifying_question_issue: issue, feature_intent: feature,
        metadata: { "exploration_focus" => { "issue_id" => stranger_issue.id } })

      expect(chat.exploration_issue).to eq(issue)
    end

    it "falls back to the linked issue when a feature conversation carries no focus" do
      chat = create(:chat_session, account: account, created_by: user, project: project,
        clarifying_question_issue: issue, feature_intent: feature)

      expect(chat.exploration_issue).to eq(issue)
    end
  end

  describe "linked sidebar broadcasts" do
    # @spec QUESTION-EXPLORATION-007
    it "broadcasts linked chat cards to the project stream" do
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account: account)

      create(:chat_session, account: account, created_by: user, project: project,
        clarifying_question_issue: create(:issue, project: project))

      expect(Turbo::StreamsChannel).to have_received(:broadcast_prepend_to).with(
        [ project, :chat_sessions ],
        target: "chat_sessions_list_active",
        partial: "chat_sessions/session_card",
        locals: hash_including(:chat_session)
      )
      expect(Turbo::StreamsChannel).not_to have_received(:broadcast_prepend_to).with(
        [ account, :chat_sessions ],
        anything
      )
    end

    # @spec QUESTION-EXPLORATION-018
    it "broadcasts feature conversation cards to the project stream" do
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account: account)
      feature = create(:feature_intent, project: project)

      create(:chat_session, account: account, created_by: user, project: project, feature_intent: feature)

      expect(Turbo::StreamsChannel).to have_received(:broadcast_prepend_to).with(
        [ project, :chat_sessions ],
        target: "chat_sessions_list_active",
        partial: "chat_sessions/session_card",
        locals: hash_including(:chat_session)
      )
      expect(Turbo::StreamsChannel).not_to have_received(:broadcast_prepend_to).with(
        [ account, :chat_sessions ],
        anything
      )
    end
  end

  describe "status predicates" do
    it "identifies closed sessions" do
      # @spec QUESTION-EXPLORATION-001
      chat_session.status = "closed"

      expect(chat_session).to be_closed
    end

    it "identifies a closed workspace session as read-only pending workspace reopen" do
      # @spec QUESTION-EXPLORATION-001
      expect(build(:chat_session, status: "closed", container_capability: "stopped")).to be_closed_workspace_session
      expect(build(:chat_session, status: "closed", container_capability: "none")).not_to be_closed_workspace_session
      expect(build(:chat_session, status: "active", container_capability: "stopped")).not_to be_closed_workspace_session
    end
  end

  describe "legacy provider alias" do
    it "exposes runner_id through provider_id" do
      account = create(:account)
      user = create(:user, account: account)
      runner = create(:runner, user: user, runner_key: "cursor")
      session = create(:chat_session, account: account, created_by: user, runner: runner)

      expect(session.provider_id).to eq(runner.id)
    end

    it "updates runner_id when the legacy provider_id setter is used" do
      account = create(:account)
      user = create(:user, account: account)
      runner = create(:runner, user: user, runner_key: "cursor")
      session = build(:chat_session, account: account, created_by: user)

      session.provider_id = runner.id

      expect(session.runner_id).to eq(runner.id)
    end
  end

  describe "scopes" do
    let(:account) { create(:account) }
    let(:user) { create(:user, account: account) }

    describe ".active" do
      it "returns only active sessions" do
        active = create(:chat_session, account: account, created_by: user)
        create(:chat_session, :closed, account: account, created_by: user)

        expect(described_class.active).to eq([ active ])
      end
    end

    describe ".visible" do
      it "excludes archived sessions" do
        visible = create(:chat_session, account: account, created_by: user)
        create(:chat_session, :archived, account: account, created_by: user)

        expect(described_class.visible).to eq([ visible ])
      end
    end

    describe ".idle_expired" do
      it "returns active sessions past their idle timeout" do
        expired = create(:chat_session, account: account, created_by: user, idle_timeout_at: 1.hour.ago)
        create(:chat_session, account: account, created_by: user, idle_timeout_at: 1.hour.from_now)
        create(:chat_session, :closed, account: account, created_by: user, idle_timeout_at: 1.hour.ago)

        expect(described_class.idle_expired).to eq([ expired ])
      end
    end

    describe ".with_container" do
      it "returns only container-backed sessions" do
        container_session = create(:chat_session, :workspace, account: account, created_by: user)
        create(:chat_session, account: account, created_by: user)

        expect(described_class.with_container).to eq([ container_session ])
      end
    end

    describe ".awaiting_container" do
      it "returns pending and provisioning sessions" do
        pending_session = create(:chat_session, account: account, created_by: user, container_capability: "pending")
        provisioning_session = create(:chat_session, account: account, created_by: user, container_capability: "provisioning")
        create(:chat_session, :workspace, account: account, created_by: user)

        expect(described_class.awaiting_container).to contain_exactly(pending_session, provisioning_session)
      end
    end

    describe ".rate_limited" do
      it "returns only sessions with a rate_limited_until set" do
        # @spec CHAT-API-017
        paused = create(:chat_session, account: account, created_by: user, rate_limited_until: 1.hour.from_now)
        create(:chat_session, account: account, created_by: user)

        expect(described_class.rate_limited).to eq([ paused ])
      end
    end

    describe ".rate_limited_due" do
      it "returns rate-limited sessions whose recovery window has elapsed" do
        # @spec CHAT-API-017
        due = create(:chat_session, account: account, created_by: user, rate_limited_until: 1.minute.ago)
        create(:chat_session, account: account, created_by: user, rate_limited_until: 1.hour.from_now)
        create(:chat_session, account: account, created_by: user)

        expect(described_class.rate_limited_due).to eq([ due ])
      end
    end
  end

  describe "container capability predicates" do
    it "treats none as inline only" do
      expect(build(:chat_session, container_capability: "none")).to be_inline_only
    end

    it "treats pending as pending" do
      expect(build(:chat_session, container_capability: "pending")).to be_container_pending
    end

    it "treats provisioning as provisioning" do
      expect(build(:chat_session, container_capability: "provisioning")).to be_container_provisioning
    end

    it "treats ready as ready" do
      expect(build(:chat_session, container_capability: "ready")).to be_container_ready
    end

    it "treats failed as failed" do
      expect(build(:chat_session, container_capability: "failed")).to be_container_failed
    end

    it "treats stopped as stopped" do
      expect(build(:chat_session, container_capability: "stopped")).to be_container_stopped
    end
  end

  describe "rate limit pause" do
    # @spec CHAT-API-017
    describe "#rate_limited?" do
      it "is true when rate_limited_until is in the future" do
        expect(build(:chat_session, rate_limited_until: 1.hour.from_now)).to be_rate_limited
      end

      it "is false when rate_limited_until has elapsed" do
        expect(build(:chat_session, rate_limited_until: 1.minute.ago)).not_to be_rate_limited
      end

      it "is false when rate_limited_until is nil" do
        expect(build(:chat_session, rate_limited_until: nil)).not_to be_rate_limited
      end
    end

    describe "#mark_rate_limited!" do
      it "sets rate_limited_until to the given reset time" do
        session = create(:chat_session)
        reset_at = 10.minutes.from_now

        session.mark_rate_limited!(reset_at: reset_at)

        expect(session.reload.rate_limited_until).to be_within(1.second).of(reset_at)
      end

      it "defaults to RATE_LIMIT_DEFAULT_RESET when no reset time is given" do
        session = create(:chat_session)

        session.mark_rate_limited!

        expect(session.reload.rate_limited_until).to be_within(1.second)
          .of(ChatSession::RATE_LIMIT_DEFAULT_RESET.from_now)
      end
    end

    describe "#clear_rate_limit!" do
      it "clears rate_limited_until" do
        session = create(:chat_session, rate_limited_until: 1.hour.from_now)

        session.clear_rate_limit!

        expect(session.reload.rate_limited_until).to be_nil
      end
    end

    describe "#auto_resume_rate_limited?" do
      it "defaults to true when the account has no tenant setting" do
        session = build(:chat_session)

        expect(session.auto_resume_rate_limited?).to be(true)
      end

      it "reflects the account's tenant setting when configured" do
        account = create(:account)
        create(:tenant_setting, account: account, features: { "chat_settings" => { "chat_auto_resume_rate_limited" => false } })
        session = build(:chat_session, account: account)

        expect(session.auto_resume_rate_limited?).to be(false)
      end
    end
  end

  describe "clone manifest" do
    it "returns typed entries" do
      session = build(:chat_session, clone_manifest: [
        {
          "project_id" => 42,
          "cloned_at" => "2026-07-29T19:00:00Z",
          "path" => "/workspace/projects/paid",
          "token_identity" => "github-installation"
        }
      ])

      entry = session.clone_manifest.first

      expect(entry).to be_a(ChatSession::CloneManifestEntry)
      expect(entry.project_id).to eq(42)
      expect(entry.path).to eq("/workspace/projects/paid")
      expect(entry.token_identity).to eq("github-installation")
      expect(entry.cloned_at.iso8601).to eq("2026-07-29T19:00:00Z")
    end

    it "appends and replaces entries by project id" do
      session = build(:chat_session)

      session.append_clone_manifest_entry(
        project_id: 7,
        cloned_at: Time.zone.parse("2026-07-29 19:00:00 UTC"),
        path: "/workspace/projects/api",
        token_identity: "token-a"
      )
      session.append_clone_manifest_entry(
        project_id: 7,
        cloned_at: Time.zone.parse("2026-07-29 20:00:00 UTC"),
        path: "/workspace/projects/api-v2",
        token_identity: "token-b"
      )

      expect(session.clone_manifest.size).to eq(1)
      expect(session.clone_manifest.first.path).to eq("/workspace/projects/api-v2")
    end

    it "removes entries by project id" do
      session = build(:chat_session, clone_manifest: [
        { project_id: 1, cloned_at: Time.zone.parse("2026-07-29 19:00:00 UTC"), path: "/workspace/one", token_identity: "a" },
        { project_id: 2, cloned_at: Time.zone.parse("2026-07-29 20:00:00 UTC"), path: "/workspace/two", token_identity: "b" }
      ])

      removed = session.remove_clone_manifest_entry(project_id: 1)

      expect(removed.map(&:project_id)).to eq([ 1 ])
      expect(session.clone_manifest.map(&:project_id)).to eq([ 2 ])
    end
  end

  describe "token aggregation" do
    let(:account) { create(:account) }
    let(:user) { create(:user, account: account) }
    let(:session) { create(:chat_session, account: account, created_by: user) }

    before do
      create(:token_usage, :chat, chat_session: session, input_tokens: 100, output_tokens: 50, cost_cents: 0)
      create(:token_usage, :chat, chat_session: session, input_tokens: 200, output_tokens: 75, cost_cents: 0)
    end

    describe "#total_tokens_input" do
      it "sums input_tokens across token_usages" do
        expect(session.total_tokens_input).to eq(300)
      end
    end

    describe "#total_tokens_output" do
      it "sums output_tokens across token_usages" do
        expect(session.total_tokens_output).to eq(125)
      end
    end

    describe "#total_tokens" do
      it "returns the sum of input and output tokens" do
        expect(session.total_tokens).to eq(425)
      end
    end

    describe "#estimated_cost_cents" do
      it "sums cost_cents from token_usages" do
        create(:token_usage, :chat, chat_session: session, cost_cents: 10)
        create(:token_usage, :chat, chat_session: session, cost_cents: 25)

        expect(session.estimated_cost_cents).to eq(35)
      end

      it "returns 0 with no token usages" do
        expect(session.estimated_cost_cents).to eq(0)
      end
    end
  end

  describe "#page_context" do
    it "returns the stored page context hash" do
      session = build(:chat_session,
        metadata: {
          "page_context" => {
            "url" => "https://paid.example.test/projects/99",
            "project_name" => "Acme API"
          }
        })

      expect(session.page_context).to eq(
        "url" => "https://paid.example.test/projects/99",
        "project_name" => "Acme API"
      )
    end

    it "returns an empty hash when no page context is present" do
      expect(build(:chat_session, metadata: nil).page_context).to eq({})
    end
  end

  describe "#sidebar_list_target" do
    let(:account) { create(:account) }
    let(:user) { create(:user, account: account) }

    it "targets the active list frame for non-archived sessions" do
      session = build(:chat_session, :active, account: account, created_by: user)

      expect(session.sidebar_list_target).to eq("chat_sessions_list_active")
    end

    it "targets the archived list frame for archived sessions" do
      session = build(:chat_session, :archived, account: account, created_by: user)

      expect(session.sidebar_list_target).to eq("chat_sessions_list_archived")
    end
  end

  describe "sidebar broadcasts" do
    let(:account) { create(:account) }
    let(:user) { create(:user, account: account) }

    # @spec CHAT-API-029
    it "refreshes an updated chat card in one sidebar event" do
      session = create(:chat_session, :active, account: account, created_by: user)
      expect(Turbo::StreamsChannel).to receive(:broadcast_prepend_to).with(
        [ account, :chat_sessions ],
        target: "chat_sessions_list_active",
        partial: "chat_sessions/session_card",
        locals: { chat_session: session }
      ).once
      expect(Turbo::StreamsChannel).not_to receive(:broadcast_remove_to).with(
        [ account, :chat_sessions ], target: ActionView::RecordIdentifier.dom_id(session)
      )

      session.update!(title: "Updated chat")
    end

    # @spec CHAT-API-029
    it "keeps a chat card in the active list when its runtime status becomes idle" do
      session = create(:chat_session, :active, account: account, created_by: user)
      expect(Turbo::StreamsChannel).not_to receive(:broadcast_remove_to).with(
        [ account, :chat_sessions ], target: ActionView::RecordIdentifier.dom_id(session)
      )
      expect(Turbo::StreamsChannel).to receive(:broadcast_prepend_to).with(
        [ account, :chat_sessions ],
        target: "chat_sessions_list_active",
        partial: "chat_sessions/session_card",
        locals: { chat_session: session }
      ).once

      session.update!(status: "idle")
    end

    it "prepends new sessions into the active card list container" do
      create(:chat_session, :active, account: account, created_by: user)

      expect(Turbo::StreamsChannel).to have_received(:broadcast_prepend_to).with(
        [ account, :chat_sessions ],
        target: "chat_sessions_list_active",
        partial: "chat_sessions/session_card",
        locals: { chat_session: kind_of(described_class) }
      )
    end

    it "moves archived sessions into the archived card list container on archive" do
      session = create(:chat_session, :active, account: account, created_by: user)

      session.update!(status: "archived")

      expect(Turbo::StreamsChannel).to have_received(:broadcast_remove_to).with(
        [ account, :chat_sessions ], target: ActionView::RecordIdentifier.dom_id(session)
      )
      expect(Turbo::StreamsChannel).to have_received(:broadcast_prepend_to).with(
        [ account, :chat_sessions ],
        target: "chat_sessions_list_archived",
        partial: "chat_sessions/session_card",
        locals: { chat_session: session }
      )
    end

    it "restores the old list empty state when a status change leaves it empty" do
      session = create(:chat_session, :active, account: account, created_by: user)

      session.update!(status: "archived")

      expect(Turbo::StreamsChannel).to have_received(:broadcast_append_to).with(
        [ account, :chat_sessions ],
        target: "chat_sessions_list_active",
        partial: "chat_sessions/sidebar_empty_state",
        locals: { archived_view: false }
      )
    end
  end
end
