# frozen_string_literal: true

require "rails_helper"

# @spec AGENT-HARNESS-003, MODEL-SELECTION-002
RSpec.describe Models::MetaAgentSelector do
  after { Current.user = nil }

  describe ".call" do
    let(:agent_run) { create(:agent_run) }
    let(:capable_model) { LlmModel.find_by!(model_id: "configured-mid") }
    let!(:cheap_model) { create(:llm_model, :cheap, model_id: "claude-haiku-4-5-20251001") }

    let(:successful_response) do
      instance_double(
        AgentHarness::Response,
        success?: true,
        output: '{"model": "configured-mid", "reasoning": "Complex task needs high capability", "complexity_score": 7.5}'
      )
    end

    before do
      configure_llm_routing(project: agent_run.project)
      capable_model.update!(capability_score: 9.0)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(successful_response)
    end

    it "selects a model via LLM meta-agent" do
      result = described_class.call(agent_run: agent_run)

      expect(result).to be_present
      expect(result[:model]).to eq(capable_model)
      expect(result[:selector_type]).to eq("meta_agent")
      expect(result[:reasoning]).to eq("Complex task needs high capability")
      expect(result[:complexity_score]).to eq(7.5)
    end

    it "records the tier the candidate pool was drawn from (not the LLM's reported complexity)" do
      result = described_class.call(agent_run: agent_run)

      # Default factory issue body is short, so the rules-based estimator
      # returns complexity 3.0 which maps to "low" with default thresholds
      # (low_max=3, mid_max=7). The LLM's reported complexity_score (7.5) is
      # recorded separately but does NOT change the tier — keeping the tier
      # in sync with the candidate pool the LLM was actually given to choose
      # from is essential for consistent model_selection.tier analytics.
      expect(result[:tier]).to eq("low")
      expect(result[:complexity_score]).to eq(7.5)
    end

    context "when candidates are tier-filtered" do
      let!(:low_model) { create(:llm_model, :cheap, model_id: "tier-low-agent", tier: "low", capability_score: 4.0) }
      let!(:mid_model) { create(:llm_model, model_id: "tier-mid-agent", tier: "mid", capability_score: 7.0) }

      let(:successful_response) do
        instance_double(
          AgentHarness::Response,
          success?: true,
          output: '{"model": "tier-low-agent", "reasoning": "Simple task", "complexity_score": 2.0}'
        )
      end

      before do
        LlmModel.where.not(id: [ low_model.id, mid_model.id ]).destroy_all
        # Widen the low tier so the rules-based estimator puts this run there.
        agent_run.project.update!(
          model_preferences: { "complexity_thresholds" => { "low_max" => 6, "mid_max" => 8 } }
        )
      end

      it "restricts candidates to the complexity-derived tier" do
        result = described_class.call(agent_run: agent_run)

        expect(result[:candidates].map(&:model_id)).to contain_exactly("tier-low-agent")
      end
    end

    it "limits meta-agent candidates to the run provider family" do
      anthropic_low = create(:llm_model, :cheap, model_id: "anthropic-low", provider: "anthropic", tier: "low", capability_score: 4.0)
      create(:llm_model, :cheap, model_id: "openai-low", provider: "openai", tier: "low", capability_score: 4.5)
      provider = agent_run.project.effective_owner.providers.find_by!(provider_key: "claude")
      agent_run.update!(provider: provider)

      result = described_class.call(agent_run: agent_run)

      expect(result[:candidates]).to include(anthropic_low)
      expect(result[:candidates]).to all(have_attributes(provider: "anthropic"))
    end

    it "pins fixed-model Pi runs to the configured MiniMax model" do
      minimax_model = create(:llm_model, model_id: "MiniMax-M2.7", provider: "minimax", tier: "low", capability_score: 5.0)
      create(:llm_model, :cheap, model_id: "claude-low", provider: "anthropic", tier: "low", capability_score: 4.0)
      minimax_key = create(:provider_api_key, user: agent_run.project.effective_owner, api_service_type: "minimax")
      runner = create(
        :runner,
        user: agent_run.project.effective_owner,
        runner_key: "pi",
        auth_type: "api_key",
        provider_api_key: minimax_key,
        config: { "pi" => { "api_provider" => "minimax", "model" => minimax_model.model_id } }
      )
      agent_run.update!(runner: runner)

      result = described_class.call(agent_run: agent_run)

      expect(result[:model]).to eq(minimax_model)
      expect(result[:candidates]).to eq([ minimax_model ])
      expect(AgentHarness.conductor).not_to have_received(:execute_direct)
    end

    it "includes all candidates in the result" do
      result = described_class.call(agent_run: agent_run)

      expect(result[:candidates]).to contain_exactly(capable_model, cheap_model)
    end

    # @spec MODEL-SELECTION-007
    it "excludes reserved models from the meta-agent candidate pool" do
      create(:llm_model, model_id: "claude-fable-5", display_name: "Claude Fable", tier: "low", capability_score: 10.0)

      result = described_class.call(agent_run: agent_run)

      expect(result[:candidates]).to all(satisfy { |model| !Models::RequestPolicy.reserved?(model) })
    end

    it "sends a prompt to AgentHarness with the correct parameters" do
      described_class.call(agent_run: agent_run)

      expect(AgentHarness.conductor).to have_received(:execute_direct).with(
        a_string_matching(/Select the best LLM model/), hash_including(provider: :claude,
        model: "configured-mid",
        timeout: (be > 0).and(be <= 15),
        tools: :none))
    end


    context "when meta-agent selects a cheap model for simple task" do
      let(:successful_response) do
        instance_double(
          AgentHarness::Response,
          success?: true,
          output: '{"model": "claude-haiku-4-5-20251001", "reasoning": "Simple task, cheap model sufficient", "complexity_score": 2.0}'
        )
      end

      it "selects the cheap model" do
        result = described_class.call(agent_run: agent_run)

        expect(result[:model]).to eq(cheap_model)
        expect(result[:complexity_score]).to eq(2.0)
      end
    end

    context "when AgentHarness returns a failed response" do
      let(:successful_response) do
        instance_double(AgentHarness::Response, success?: false)
      end

      it "returns nil" do
        expect(described_class.call(agent_run: agent_run)).to be_nil
      end
    end

    context "when AgentHarness raises an error" do
      before do
        allow(AgentHarness.conductor).to receive(:execute_direct).and_raise(AgentHarness::Error, "API error")
      end

      it "returns nil" do
        expect(described_class.call(agent_run: agent_run)).to be_nil
      end
    end

    context "when the response selects an unavailable model" do
      let(:successful_response) do
        instance_double(
          AgentHarness::Response,
          success?: true,
          output: '{"model": "nonexistent-model", "reasoning": "bad pick"}'
        )
      end

      it "returns nil" do
        expect(described_class.call(agent_run: agent_run)).to be_nil
      end
    end

    context "when the response is malformed JSON" do
      let(:successful_response) do
        instance_double(
          AgentHarness::Response,
          success?: true,
          output: "not json at all"
        )
      end

      it "returns nil" do
        expect(described_class.call(agent_run: agent_run)).to be_nil
      end
    end

    context "when no models are available" do
      before { LlmModel.destroy_all }

      it "returns nil without calling AgentHarness" do
        result = described_class.call(agent_run: agent_run)

        expect(result).to be_nil
        expect(AgentHarness.conductor).not_to have_received(:execute_direct)
      end
    end

    context "when project has excluded models" do
      before do
        agent_run.project.update!(model_preferences: { "excluded_model_ids" => [ "claude-haiku-4-5-20251001" ] })
      end

      it "excludes those models from candidates" do
        result = described_class.call(agent_run: agent_run)

        expect(result[:candidates]).to eq([ capable_model ])
      end
    end

    context "when complexity_score is out of range" do
      let(:successful_response) do
        instance_double(
          AgentHarness::Response,
          success?: true,
          output: '{"model": "configured-mid", "reasoning": "test", "complexity_score": 15.0}'
        )
      end

      it "clamps the complexity score to valid range" do
        result = described_class.call(agent_run: agent_run)

        expect(result[:complexity_score]).to eq(10.0)
      end
    end

    context "when response contains JSON wrapped in markdown" do
      let(:successful_response) do
        instance_double(
          AgentHarness::Response,
          success?: true,
          output: "Here is my selection:\n```json\n{\"model\": \"configured-mid\", \"reasoning\": \"best fit\"}\n```"
        )
      end

      it "extracts the JSON and selects the model" do
        result = described_class.call(agent_run: agent_run)

        expect(result[:model]).to eq(capable_model)
      end
    end
  end
end
