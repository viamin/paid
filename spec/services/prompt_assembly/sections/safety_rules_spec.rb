# frozen_string_literal: true

require "spec_helper"
require_relative "../../../../app/services/prompt_assembly/sections/base"
require_relative "../../../../app/services/prompt_assembly/sections/safety_rules"

RSpec.describe PromptAssembly::Sections::SafetyRules, :no_db do
  [ :SAFETY_RULES, :TEST_WRITING_SAFETY_RULES, :NO_DATABASE_SAFETY_RULES ].each do |variant|
    context "with #{variant}" do
      subject(:rules) { described_class.const_get(variant) }

      # @spec PROMPT-ASSEMBLY-033
      it "provides bounded GitHub proxy access with both run-scoped authentication headers" do
        expect(rules).to include('"$GITHUB_API_URL/repos/<owner>/<repo>/pulls/<number>"')
        expect(rules).to include('-H "X-Agent-Run-Id: $AGENT_RUN_ID"')
        expect(rules).to include('-H "X-Proxy-Token: $PROXY_TOKEN"')
        expect(rules).to include("--fail-with-body --connect-timeout 10 --max-time 30")
      end

      # @spec PROMPT-ASSEMBLY-033
      it "explains credential and approval boundaries without requiring infrastructure inspection" do
        expect(rules).to include("Do not assume `gh` is installed")
        expect(rules).to include("Do not print credentials or inspect credential-helper scripts")
        expect(rules.gsub(/\s+/, " ")).to include("report the blocked operation and error")
      end
    end
  end
end
