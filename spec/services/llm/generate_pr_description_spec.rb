# frozen_string_literal: true

require "rails_helper"

RSpec.describe Llm::GeneratePrDescription do
  before { configure_llm_routing()
    allow_any_instance_of(described_class).to receive(:sleep) # rubocop:disable RSpec/AnyInstance
   }

  after { Current.user = nil }


  let(:agent_summary) { "Added OAuth middleware and user session management." }
  let(:issue_title) { "Add OAuth support" }
  let(:issue_body) { "We need OAuth2 support for third-party integrations." }
  let(:generated_description) do
    <<~DESC
      ## Summary

      Adds OAuth2 middleware to enable third-party integrations, allowing users to authenticate via external providers.

      ## Changes

      - **Auth middleware**: New OAuth2 middleware handling token exchange and session creation
      - **User sessions**: Extended session model to support OAuth-based sessions with configurable TTL
    DESC
  end

  describe ".call" do
    it "returns an LLM-generated PR description" do
      response = instance_double(AgentHarness::Response, success?: true, output: generated_description)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(
        agent_summary: agent_summary,
        issue_title: issue_title,
        issue_body: issue_body
      )

      expect(result).to eq(generated_description.strip)
      expect(AgentHarness.conductor).to have_received(:execute_direct).with(
        a_string_including("Lead with", "Agent Output", agent_summary), hash_including(provider: :claude,
        model: "configured-mid",
        timeout: (be > 0).and(be <= described_class::TIMEOUT),
        tools: :none,
        dangerous_mode: false, mcp_servers: [], provider_runtime: an_instance_of(AgentHarness::ProviderRuntime)))
    end


    # @spec LLM-ROUTING-003
    it "identifies the configured subscription request as a text operation" do
      response = instance_double(AgentHarness::Response, success?: true, output: generated_description)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      described_class.call(agent_summary: agent_summary)

      expect(AgentHarness.conductor).to have_received(:execute_direct) do |_prompt, **opts|
        expect(opts).to include(mode: :text)
      end
    end

    it "produces an identical request regardless of host-process cwd (#1140 regression)" do
      allow(Llm::Request).to receive(:new).and_wrap_original do |original, **options|
        original.call(**options, clock: ->(_) { 100.0 })
      end
      response = instance_double(AgentHarness::Response, success?: true, output: generated_description)
      captured = []
      allow(AgentHarness.conductor).to receive(:execute_direct) do |prompt, **opts|
        captured << [ prompt, opts.merge(provider_runtime: opts[:provider_runtime]&.to_h) ]
        response
      end

      [ "/tmp", Rails.root.to_s ].each do |dir|
        Dir.chdir(dir) do
          described_class.call(agent_summary: agent_summary, issue_title: issue_title, issue_body: issue_body)
        end
      end

      expect(captured.map(&:first).uniq.size).to eq(1)
      expect(captured.map(&:last).uniq.size).to eq(1)
    end

    it "passes tools: :none to disable CLI tool access during text-only generation" do
      response = instance_double(AgentHarness::Response, success?: true, output: generated_description)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      described_class.call(
        agent_summary: agent_summary,
        issue_title: issue_title,
        issue_body: issue_body
      )

      expect(AgentHarness.conductor).to have_received(:execute_direct)
        .with(anything, hash_including(tools: :none))
    end

    it "includes issue context in the prompt" do
      response = instance_double(AgentHarness::Response, success?: true, output: generated_description)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      described_class.call(
        agent_summary: agent_summary,
        issue_title: issue_title,
        issue_body: issue_body
      )

      expect(AgentHarness.conductor).to have_received(:execute_direct) do |prompt, **_opts|
        expect(prompt).to include(issue_title)
        expect(prompt).to include(issue_body)
      end
    end

    it "handles missing issue context gracefully" do
      response = instance_double(AgentHarness::Response, success?: true, output: generated_description)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq(generated_description.strip)
      expect(AgentHarness.conductor).to have_received(:execute_direct) do |prompt, **_opts|
        expect(prompt).to include("N/A")
      end
    end

    it "returns nil for blank agent_summary" do
      expect(described_class.call(agent_summary: "")).to be_nil
      expect(described_class.call(agent_summary: nil)).to be_nil
    end

    it "returns nil when agent_harness returns a failed response after exhausting retries" do
      response = instance_double(AgentHarness::Response, success?: false, output: "", error: "overloaded")
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to be_nil
      expect(AgentHarness.conductor).to have_received(:execute_direct).exactly(described_class::MAX_ATTEMPTS).times
    end

    it "returns nil when output is blank" do
      response = instance_double(AgentHarness::Response, success?: true, output: "  \n  ")
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to be_nil
    end

    it "retries on ProviderError and returns nil after exhausting attempts" do
      allow(AgentHarness.conductor).to receive(:execute_direct)
        .and_raise(AgentHarness::ProviderError.new("Provider unavailable"))

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to be_nil
      expect(AgentHarness.conductor).to have_received(:execute_direct).exactly(described_class::MAX_ATTEMPTS).times
    end

    it "retries on TimeoutError and returns nil after exhausting attempts" do
      allow(AgentHarness.conductor).to receive(:execute_direct)
        .and_raise(AgentHarness::TimeoutError.new("Timed out"))

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to be_nil
      expect(AgentHarness.conductor).to have_received(:execute_direct).exactly(described_class::MAX_ATTEMPTS).times
    end

    it "retries on RateLimitError and returns nil after exhausting attempts" do
      allow(AgentHarness.conductor).to receive(:execute_direct)
        .and_raise(AgentHarness::RateLimitError.new("Rate limited"))

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to be_nil
      expect(AgentHarness.conductor).to have_received(:execute_direct).exactly(described_class::MAX_ATTEMPTS).times
    end

    it "sleeps for RETRY_DELAYS in order across retries" do
      sleep_args = []
      allow_any_instance_of(described_class).to receive(:sleep) { |_, delay| sleep_args << delay } # rubocop:disable RSpec/AnyInstance
      allow(AgentHarness.conductor).to receive(:execute_direct)
        .and_raise(AgentHarness::ProviderError.new("Provider unavailable"))

      described_class.call(agent_summary: agent_summary)

      expect(sleep_args).to eq(described_class::RETRY_DELAYS)
    end

    it "succeeds when a transient failure is followed by success on retry" do
      failed = instance_double(AgentHarness::Response, success?: false, output: "", error: "overloaded")
      success = instance_double(AgentHarness::Response, success?: true, output: generated_description)
      allow(AgentHarness.conductor).to receive(:execute_direct)
        .and_return(failed, success)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq(generated_description.strip)
      expect(AgentHarness.conductor).to have_received(:execute_direct).twice
    end

    it "succeeds when a raised exception is followed by success on retry" do
      success = instance_double(AgentHarness::Response, success?: true, output: generated_description)
      attempts = 0
      allow(AgentHarness.conductor).to receive(:execute_direct) do
        attempts += 1
        raise AgentHarness::ProviderError.new("Provider unavailable") if attempts == 1
        success
      end

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq(generated_description.strip)
      expect(AgentHarness.conductor).to have_received(:execute_direct).twice
    end

    it "does not retry when a successful response has blank output" do
      response = instance_double(AgentHarness::Response, success?: true, output: "  \n  ")
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      described_class.call(agent_summary: agent_summary)

      expect(AgentHarness.conductor).to have_received(:execute_direct).once
    end

    it "lets non-retryable AgentHarness errors propagate to the caller" do
      allow(AgentHarness.conductor).to receive(:execute_direct)
        .and_raise(AgentHarness::AuthenticationError.new("Invalid key"))

      expect {
        described_class.call(agent_summary: agent_summary)
      }.to raise_error(AgentHarness::AuthenticationError)
    end

    it "truncates long agent summaries in the prompt" do
      long_summary = "x" * 30_000
      response = instance_double(AgentHarness::Response, success?: true, output: "Description")
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      described_class.call(agent_summary: long_summary)

      expect(AgentHarness.conductor).to have_received(:execute_direct) do |prompt, **_opts|
        expect(prompt).not_to include(long_summary)
      end
    end

    it "truncates long issue bodies in the prompt" do
      long_body = "y" * 10_000
      response = instance_double(AgentHarness::Response, success?: true, output: "Description")
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      described_class.call(
        agent_summary: agent_summary,
        issue_body: long_body
      )

      expect(AgentHarness.conductor).to have_received(:execute_direct) do |prompt, **_opts|
        expect(prompt).not_to include(long_body)
      end
    end

    it "lets unexpected (non-AgentHarness) errors propagate to the caller" do
      allow(AgentHarness.conductor).to receive(:execute_direct)
        .and_raise(Encoding::UndefinedConversionError.new("incompatible encoding"))

      expect {
        described_class.call(agent_summary: agent_summary)
      }.to raise_error(Encoding::UndefinedConversionError)
    end

    it "strips quotes wrapping a markdown fence from the output" do
      quoted_fenced = %("```markdown\n## Summary\n\nSome description\n```")
      response = instance_double(AgentHarness::Response, success?: true, output: quoted_fenced)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq("## Summary\n\nSome description")
    end

    it "strips outer markdown code fences from the output" do
      fenced = "```markdown\n## Summary\n\nSome description\n```"
      response = instance_double(AgentHarness::Response, success?: true, output: fenced)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq("## Summary\n\nSome description")
    end

    it "strips surrounding ASCII quotes from the output" do
      quoted = %("## Summary\n\nSome description")
      response = instance_double(AgentHarness::Response, success?: true, output: quoted)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq("## Summary\n\nSome description")
    end

    it "strips surrounding backticks from the output" do
      quoted = "`## Summary\n\nSome description`"
      response = instance_double(AgentHarness::Response, success?: true, output: quoted)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq("## Summary\n\nSome description")
    end

    it "strips surrounding curly double quotes from the output" do
      quoted = "\u201C## Summary\n\nSome description\u201D"
      response = instance_double(AgentHarness::Response, success?: true, output: quoted)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq("## Summary\n\nSome description")
    end

    it "strips surrounding curly single quotes from the output" do
      quoted = "\u2018## Summary\n\nSome description\u2019"
      response = instance_double(AgentHarness::Response, success?: true, output: quoted)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result).to eq("## Summary\n\nSome description")
    end

    it "truncates descriptions exceeding MAX_DESCRIPTION_LENGTH" do
      long_description = "A" * 60_000
      response = instance_double(AgentHarness::Response, success?: true, output: long_description)
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response)

      result = described_class.call(agent_summary: agent_summary)

      expect(result.length).to be <= described_class::MAX_DESCRIPTION_LENGTH
    end
  end
end
