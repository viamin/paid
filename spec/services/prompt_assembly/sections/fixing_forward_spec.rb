# frozen_string_literal: true

require "spec_helper"
require "ostruct"
require_relative "../../../../app/services/prompt_assembly/sections/base"
require_relative "../../../../app/services/prompt_assembly/section"
require_relative "../../../../app/services/prompt_assembly/profile"
require_relative "../../../../app/services/prompt_assembly/sections/fixing_forward"

RSpec.describe PromptAssembly::Sections::FixingForward, :no_db do
  let(:context) do
    OpenStruct.new(issue: nil, project: nil, github_client: nil, agent_run: agent_run,
      issue_comments: [], unavailable_content_issue_ids: [])
  end
  let(:agent_run) { OpenStruct.new(goal: goal) }
  let(:goal) { "create_pr" }

  # The guidance is prose, so assertions compare whitespace-normalized text.
  def normalized(text)
    text.to_s.gsub(/\s+/, " ")
  end

  describe "the operating principle" do
    it "treats an obstacle as work to resolve" do
      guidance = normalized(described_class.guidance_for(agent_run))

      expect(guidance).to include("Treat an obstacle as work to resolve")
      expect(guidance).to include("correcting the cause and verifying the result")
      expect(guidance).to include("Stop only the action that needs the missing condition")
      expect(guidance).to include("continue the independent work inside the delegated scope")
      expect(guidance).to include("Name the owner, the next action, and the evidence that lets work resume")
    end

    it "keeps project policies, holds, trust boundaries and required verification in force" do
      guidance = normalized(described_class.guidance_for(agent_run))

      expect(guidance).to include("Never weaken, skip, or bypass a required check")
      expect(guidance).to include(
        "Keep every project policy, explicit hold, trust boundary, and required verification in force"
      )
    end
  end

  describe "the coding role" do
    let(:goal) { "create_pr" }

    it "may repair a defect and verify the result" do
      guidance = normalized(described_class.guidance_for(agent_run))

      expect(guidance).to include("You may repair a defect in this run")
      expect(guidance).to include("correct an invocation that points at a stale path")
      expect(guidance).to include("re-run the check that proves the repair")
      expect(guidance).to include("A missing prerequisite is work, not a stop")
    end

    it "does not claim an assessment-only authority" do
      guidance = described_class.guidance_for(agent_run)

      expect(guidance).not_to include("This run is report-only")
      expect(guidance).not_to include("You do not change code in this run")
    end
  end

  describe "the review role" do
    let(:goal) { "review" }

    it "identifies the smallest repair and the check that will prove it" do
      guidance = normalized(described_class.guidance_for(agent_run))

      expect(guidance).to include("You do not change code in this run")
      expect(guidance).to include(
        "Identify the smallest repair that resolves the finding and the check that will prove it"
      )
      expect(guidance).to include(
        "name the missing prerequisite, the next action, and how to obtain it instead of dropping the check"
      )
    end

    # @spec PROMPT-ASSEMBLY-034
    it "records the review role as structured provenance metadata" do
      section = described_class.call(context)

      expect(section.metadata).to eq(role: described_class::REVIEW_ROLE)
    end
  end

  describe "the report-only role" do
    let(:goal) { "layered_verification_audit" }

    it "reports missing evidence and may not write" do
      guidance = normalized(described_class.guidance_for(agent_run))

      expect(guidance).to include("This run is report-only")
      expect(guidance).to include("it may not modify source, configuration, intent, or tests")
      expect(guidance).to include("Report the missing evidence and recommend how to obtain it")
      expect(guidance).to include("A missing prerequisite is never permission to write")
    end
  end

  describe ".role_for" do
    it "maps review runs to the review role" do
      expect(described_class.role_for(OpenStruct.new(goal: "review"))).to eq(described_class::REVIEW_ROLE)
    end

    it "maps assessment runs to the report-only role" do
      %w[analyze_issue maintenance layered_verification_audit].each do |goal|
        expect(described_class.role_for(OpenStruct.new(goal: goal))).to eq(described_class::REPORT_ONLY_ROLE)
      end
    end

    it "maps implementation runs to the coding role" do
      expect(described_class.role_for(OpenStruct.new(goal: "create_pr"))).to eq(described_class::CODING_ROLE)
    end

    it "maps a run without a goal to the coding role" do
      expect(described_class.role_for(nil)).to eq(described_class::CODING_ROLE)
    end
  end

  describe "the contributed section" do
    it "is a trusted, required instruction" do
      section = described_class.call(context)

      expect(section.key).to eq(:fixing_forward)
      expect(section.trust_level).to eq(:trusted)
      expect(section.required?).to be true
      expect(section.inclusion_reason).to eq("factory-wide fixing-forward guidance for the coding role")
    end

    # @spec PROMPT-ASSEMBLY-034
    it "records the run role as structured provenance metadata" do
      section = described_class.call(context)

      expect(section.metadata).to eq(role: described_class::CODING_ROLE)
    end

    it "renders the role guidance exactly once" do
      section = described_class.call(context)

      expect(section.content.scan(/^# Fixing Forward$/).length).to eq(1)
      expect(section.content).to eq(described_class.guidance_for(agent_run))
    end
  end
end
