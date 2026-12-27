# frozen_string_literal: true

require "rails_helper"

# @spec CREATE-FEATURE-001
# @spec CREATE-FEATURE-002
RSpec.describe Prompts::BuildForCreateFeature do
  let(:feature_brief) do
    {
      "title" => "Add dark mode",
      "problem" => "Users want a dark theme to reduce eye strain at night",
      "desired_behavior" => "Toggling dark mode switches the UI to a dark color palette across all pages",
      "constraints" => [ "Must support system preference detection", "No flash of light theme on load" ],
      "rejected_alternatives" => [ "CSS-only variables — rejected because we need server-side rendering support" ],
      "scope" => {
        "in" => [ "Color palette", "Toggle in settings", "Persistence" ],
        "out" => [ "Themed syntax highlighting in code blocks" ]
      },
      "done_criteria" => "Dark mode is toggleable, persists, respects system preference, and passes visual regression tests",
      "lid_requested" => false,
      "target_rdr_number" => nil
    }
  end
  let(:problem_framing) do
    {
      "observations" => [ "Reviewers wait for assignment context" ],
      "evidence_references" => [ "Support ticket #123" ],
      "affected_stakeholders" => [ "Reviewers", "Authors" ],
      "selected_framing" => "Reduce avoidable reviewer waiting time",
      "selected_framing_rationale" => "Waiting time dominates the review cost",
      "alternative_framings" => [ "Increase reviewer capacity" ],
      "unresolved_assumptions" => [ "Notifications reach active reviewers" ],
      "desired_outcome" => "Review waiting time decreases",
      "reconsideration_conditions" => [ "Waiting time does not improve after adoption" ]
    }
  end
  let(:enriched_feature_brief) { feature_brief.merge("problem_framing" => problem_framing) }

  describe ".call" do
    it "returns a String prompt that contains the feature brief and instructions" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief,
        feature_flags_pattern: true
      )

      expect(prompt).to include(
        "Add dark mode",
        "docs/rdrs/README.md",
        "Rollout Guard",
        "feature flag or",
        "config gate",
        "enablement surface",
        "FeatureFlags::DEFINITIONS",
        "FeatureFlags.enabled?",
        "cleanup criteria"
      )
    end

    it "tells the agent to derive the RDR number from the repo (with target override)" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(prompt).to include("find the highest")
      expect(prompt).to include("existing number")
      expect(prompt).to include("target_rdr_number")
    end

    it "instructs the agent to emit open decisions in the structured block, never invented" do # @spec FEATURE-APPROVAL-019
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(prompt).to include("feature-decisions-start")
      expect(prompt).to include("feature-decisions-end")
      expect(prompt).to include('"kind": "question"')
      expect(prompt).to include('"kind": "inferred_decision"')
      expect(prompt).to include('"design_claim"')
      expect(prompt).to include("Emit the block only when at least one genuine open")
      expect(prompt).to include("never invent")
    end

    it "instructs the agent to decompose the RDR into an issue tree" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(prompt).to include("Decompose")
      expect(prompt).to include("epic issue")
      expect(prompt).to include("final RDR closeout/validation issue")
      expect(prompt).to include("docs/rdrs/closeout-checklist.md")
      expect(prompt).to include("paid:dependencies:start", "Implementation of", "Acceptance of")
      expect(prompt).to include("Part of RDR-0XX")
    end

    # @spec AUTO-MERGE-009
    it "instructs the agent to hold the docs-only PR for human review" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(prompt).to include('"$GITHUB_API_URL/repos/<owner>/<repo>/issues/<pr_number>/labels"')
      expect(prompt).to include('"X-Agent-Run-Id: $AGENT_RUN_ID"')
      expect(prompt).to include('"X-Proxy-Token: $PROXY_TOKEN"')
    end

    it "honours a pinned target_rdr_number when present" do
      brief = feature_brief.merge("target_rdr_number" => 99)

      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: brief
      )

      expect(prompt).to include("Target RDR number: 99")
    end

    it "uses '(derive from repo)' when no target_rdr_number is set" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(prompt).to include("Target RDR number: (derive from repo)")
    end

    it "renders scope (in) and scope (out) sections" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(prompt).to include("Scope (in)")
      expect(prompt).to include("Color palette")
      expect(prompt).to include("Scope (out)")
      expect(prompt).to include("Themed syntax highlighting in code blocks")
    end

    it "tolerates string-keyed scope and array-of-strings fields" do
      brief = feature_brief.transform_keys(&:to_s)
      brief["scope"] = brief["scope"].transform_keys(&:to_s)
      brief["constraints"] = brief["constraints"]
      brief["rejected_alternatives"] = brief["rejected_alternatives"]

      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: brief
      )

      expect(prompt).to include("Add dark mode")
    end

    it "returns the FALLBACK_PROMPT-shaped output when the DB prompt is missing" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(prompt).to include("# Task")
      expect(prompt).to include("# Feature brief")
      expect(prompt).to include("# Instructions")
      expect(prompt).to include("# Rules")
    end

    # @spec FEATURE-CREATION-008
    it "renders problem framing with evidence, hypotheses, and outcome distinctly" do
      prompt = described_class.call(project_name: "Paid", full_name: "viamin/paid", feature_brief: enriched_feature_brief)

      expect(prompt).to include(
        "Problem framing:",
        "Supplied evidence/references:",
        "Proposed selected framing (not user-confirmed",
        "Unresolved assumptions / AI hypotheses:",
        "Desired user outcome (not yet achieved):",
        "Conditions to reconsider:"
      )
      expect(prompt).not_to include("User-confirmed selected framing")
      expect(prompt).to include(*problem_framing.values.flatten)
      expect(prompt).to include("notifications are delivered correctly")
    end

    it "labels a selected framing user-confirmed only when the brief asserts the confirmation flag" do
      brief = enriched_feature_brief.deep_merge("problem_framing" => { "selected_framing_confirmed" => true })

      prompt = described_class.call(project_name: "Paid", full_name: "viamin/paid", feature_brief: brief)

      expect(prompt).to include("User-confirmed selected framing:")
      expect(prompt).not_to include("Proposed selected framing")
    end

    it "treats an explicit false confirmation flag as unconfirmed" do
      brief = enriched_feature_brief.deep_merge("problem_framing" => { "selected_framing_confirmed" => false })

      prompt = described_class.call(project_name: "Paid", full_name: "viamin/paid", feature_brief: brief)

      expect(prompt).to include("Proposed selected framing (not user-confirmed")
      expect(prompt).not_to include("User-confirmed selected framing")
    end

    it "treats a string confirmation flag as unconfirmed" do
      brief = enriched_feature_brief.deep_merge("problem_framing" => { "selected_framing_confirmed" => "true" })

      prompt = described_class.call(project_name: "Paid", full_name: "viamin/paid", feature_brief: brief)

      expect(prompt).to include("Proposed selected framing (not user-confirmed")
      expect(prompt).not_to include("User-confirmed selected framing")
    end

    it "does not add a problem-framing section for an ordinary brief" do
      prompt = described_class.call(project_name: "Paid", full_name: "viamin/paid", feature_brief: feature_brief)

      expect(prompt).not_to include("Problem framing:")
    end
  end

  describe "LID integration" do
    it "includes LID Integration section when lid_mode is set" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief,
        lid_mode: "full"
      )

      expect(prompt).to include("# LID Integration")
      expect(prompt).to include("LID-aware from the start")
      expect(prompt).to include("@spec")
      expect(prompt).to include("lid_planning")
    end

    it "includes LID Bootstrap section when lid_requested is true and lid_mode is nil" do
      brief = feature_brief.merge("lid_requested" => true)

      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: brief,
        lid_mode: nil
      )

      expect(prompt).to include("# LID Bootstrap")
      expect(prompt).to include("lid_planning")
      expect(prompt).to include("adoption")
      expect(prompt).to include("Defer Step 6")
      expect(prompt).to include("file only the RDR docs-only PR")
    end

    it "omits LID sections when lid_mode is nil and lid_requested is false" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(prompt).not_to include("# LID Integration")
      expect(prompt).not_to include("# LID Bootstrap")
    end

    it "includes the lid_mode value in the rendered prompt" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief,
        lid_mode: "scoped"
      )

      expect(prompt).to include("`scoped`")
    end
  end

  describe "rollout guard rule" do
    # @spec RDR-ROLLOUT-GUARD-003
    it "names the paid FeatureFlags wiring when the API pattern is detected" do
      prompt = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief,
        feature_flags_pattern: true
      )

      expect(prompt).to include("FeatureFlags::DEFINITIONS")
      expect(prompt).to include("FeatureFlags.enabled?(:flag_name, project:)")
      expect(prompt).not_to include("repository's own flag or config mechanism")
    end

    # @spec RDR-ROLLOUT-GUARD-004
    it "uses the repository's own flag mechanism without the API pattern" do
      prompt = described_class.call(
        project_name: "Forager",
        full_name: "viamin/Forager-iOS",
        feature_brief: feature_brief,
        feature_flags_pattern: false
      )

      expect(prompt).to include("repository's own flag or config mechanism")
      expect(prompt).to include("enablement surface")
      expect(prompt).not_to include("FeatureFlags::DEFINITIONS")
      expect(prompt).not_to include("FeatureFlags.enabled?")
    end

    # @spec RDR-ROLLOUT-GUARD-004
    it "defaults to the generic rule so an undetected project is never told to port a flag system" do
      prompt = described_class.call(
        project_name: "Forager",
        full_name: "viamin/Forager-iOS",
        feature_brief: feature_brief
      )

      expect(prompt).not_to include("FeatureFlags::DEFINITIONS")
      expect(prompt).to include("repository's own flag or config mechanism")
    end
  end

  describe "DB-prompt routing" do
    it "uses the DB prompt when one is seeded for coding.create_feature_prompt" do
      prompt = Prompt.find_or_create_by!(slug: Prompts::BuildForCreateFeature::PROMPT_SLUG) do |record|
        record.name = "Create feature prompt"
        record.category = "coding"
      end
      version = prompt.create_version!(
        template: "DB prompt for {{project_name}}: {{feature_brief}}"
      )

      result = described_class.call(
        project_name: "Paid",
        full_name: "viamin/paid",
        feature_brief: feature_brief
      )

      expect(result).to eq(version.render(
        project_name: "Paid",
        feature_brief: result.split(": ", 2).last.split("\n").first
      )).or include("DB prompt for Paid")
      expect(result).to include("DB prompt for Paid")
      # @spec DEPENDENCY-DECLARATIONS-016
      expect(result).to include("paid:dependencies:start", "Implementation of", "Acceptance of")
    end
  end

  describe "FALLBACK_PROMPT" do
    it "is exposed as a constant so the seed can reference it" do
      expect(described_class::FALLBACK_PROMPT).to be_a(String)
      expect(described_class::FALLBACK_PROMPT).to include("docs/rdrs/")
    end
  end
end
