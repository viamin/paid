# frozen_string_literal: true

require "spec_helper"
require "active_support/all"
require "set"
require_relative "../../../app/services/issues/dependency_block"
require_relative "../../../app/services/issues/parse_dependencies"

RSpec.describe Issues::ParseDependencies, :no_db do
  describe ".extract_legacy migration preview" do
    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-002
    it "extracts bare dependency list items without treating following prose as dependencies" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          - #4263
          - [ ] #4268
          1. viamin/paid#4263

          Filed implementation tree: #4326 (umbrella), #4327–#4333 (planning and phases), #4334 (closeout).
        BODY
        comments: []
      )

      expect(local_deps).to eq(4263 => false, 4268 => false)
      expect(cross_deps).to eq([ "viamin", "paid", 4263 ] => false)
    end

    # @spec DEPENDENCY-DECLARATIONS-001
    it "ignores indented code-block examples that resemble dependency list items" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
              - #4326
          - #41
        BODY
        comments: []
      )

      expect(local_deps).to eq(41 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-003
    it "keeps explicit inline and deployment directives in dependency-section prose" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          This work depends on #9043 and awaits deployment of owner/repo#9044.
          Implementation inventory: #9045.
        BODY
        comments: []
      )

      expect(local_deps).to eq(9043 => false)
      expect(cross_deps).to eq([ "owner", "repo", 9044 ] => true)
    end

    # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-009
    it "excludes attributed and quoted directives while keeping a current-item directive inside a dependency section" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          Issue #500 depends on #41.
          `Depends on #42`
          Issue #100 depends on #43.
        BODY
        comments: [],
        current_issue_number: 100
      )

      expect(local_deps).to eq(43 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "excludes a dependency-section bullet that describes another issue's prerequisites" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Rollout / dependency
          - Draft because #4868 depends on #4863 and awaits deployment of #4761.

          Closes #4868
        BODY
        comments: [],
        current_issue_number: 4981
      )

      expect(local_deps).to eq({})
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "excludes the exact comma-attributed related-work prerequisite from #5236" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "This setup/save correction does not prove request-level privacy enforcement: the separate verified configuration-loss gap remains #4707, blocked by viamin/agent-harness#557.",
        current_issue_number: 5236
      )

      expect(local_deps).to eq({})
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-006, DEPENDENCY-DECLARATIONS-009
    it "keeps a list item's declaration while excluding a folded comma-attributed related-work prerequisite" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n- #42\n  Related work remains #4707, blocked by owner/repo#557.\n",
        current_issue_number: 5236
      )

      expect(local_deps).to eq(42 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-009
    it "retains #4707's comma-attributed declaration when it is the current item" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "Issue #4707, is blocked by viamin/agent-harness#557.",
        current_issue_number: 4707
      )

      expect(local_deps).to eq({})
      expect(cross_deps).to eq([ "viamin", "agent-harness", 557 ] => false)
    end

    # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-009
    it "does not suppress a declaration after an unrelated earlier issue reference" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "Related work #4707 is tracked separately. Blocked by owner/repo#557.",
        current_issue_number: 5236
      )

      expect(local_deps).to eq({})
      expect(cross_deps).to eq([ "owner", "repo", 557 ] => false)
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-009
    it "keeps direct and current-item declarations in a dependency section" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          - #41
          - Issue #4981 depends on #42
          - Deployment of owner/repo#43
          Depends on owner/repo#44
        BODY
        comments: [],
        current_issue_number: 4981
      )

      expect(local_deps).to eq(41 => false, 42 => false)
      expect(cross_deps).to eq(
        [ "owner", "repo", 43 ] => true,
        [ "owner", "repo", 44 ] => false
      )
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-003
    it "keeps a bare declaration beside a directive in the same list item" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n- #41; depends on #42\n",
        comments: []
      )

      expect(local_deps).to eq(41 => false, 42 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-009
    it "keeps a bare declaration before another issue's dependency in the same list item" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n- #42; Issue #500 depends on #41.\n",
        current_issue_number: 100
      )

      expect(local_deps).to eq(42 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-009
    it "keeps a bare declaration before another issue's deployment dependency" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n- #42; Issue #500 awaits deployment of #41.\n",
        current_issue_number: 100
      )

      expect(local_deps).to eq(42 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-009
    it "ignores another issue's negative dependency while keeping a bare declaration" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n- #42; Issue #500 is not blocked by #41.\n",
        current_issue_number: 100
      )

      expect(local_deps).to eq(42 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-009
    it "ignores another issue having no dependency while keeping a bare declaration" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n- #42; Issue #500 has no dependency on #41.\n",
        current_issue_number: 100
      )

      expect(local_deps).to eq(42 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-009
    it "does not remove this issue's dependency for another issue's removal comment" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "Depends on #41",
        comments: [ "## Dependencies\n- Issue #500 no longer depends on #41.\n" ],
        current_issue_number: 100
      )

      expect(local_deps).to eq(41 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-009
    it "still applies this issue's removal inside a dependency section" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "Depends on #41",
        comments: [ "## Dependencies\n- Issue #100 no longer depends on #41.\n" ],
        current_issue_number: 100
      )

      expect(local_deps).to eq({})
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-009
    it "does not treat a quoted directive in a list item as a declaration" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n- `Depends on #41`\n- #42\n",
        current_issue_number: 100
      )

      expect(local_deps).to eq(42 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "ignores two attributed dependencies joined in one sentence" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n- Issue #500 depends on #41 and issue #600 depends on #42.\n",
        current_issue_number: 100
      )

      expect(local_deps).to eq({})
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "keeps a directive after another directive in the same clause" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "Depends on #41 also depends on #42",
        comments: [],
        current_issue_number: 100
      )

      expect(local_deps).to eq(41 => false, 42 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-004
    it "ends bare-reference admission at a nested heading" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          - #9043

          ### Implementation Sub-Issues
          - [ ] #9044 (depends on #9043)
        BODY
        comments: []
      )

      expect(local_deps).to eq(9043 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-006
    it "extracts refs folded into list-item continuation lines" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          - #41,
            #42
          - [ ] Awaits work on
                owner/repo#43
        BODY
        comments: []
      )

      expect(local_deps).to eq(41 => false, 42 => false)
      expect(cross_deps).to eq([ "owner", "repo", 43 ] => false)
    end

    # @spec DEPENDENCY-DECLARATIONS-007
    it "ignores list-style lines inside fenced code blocks in a dependency section" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          Declaration style to avoid:

          ```text
          - #4326
          ```

          ~~~
          - #4327
          ~~~

          - #41
        BODY
        comments: []
      )

      expect(local_deps).to eq(41 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-007
    it "keeps a fenced block open when it contains a different fence delimiter" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          ```text
          ~~~
          - #4326
          ```
        BODY
        comments: []
      )

      expect(local_deps).to eq({})
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-007
    it "requires a closing fence at least as long as its opening fence" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          ````text
          - #4326
          ```
          - #4327
          ````

          - #41
        BODY
        comments: []
      )

      expect(local_deps).to eq(41 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-002, DEPENDENCY-DECLARATIONS-006
    it "does not admit indented prose that follows no list item" do
      local_deps, _cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          Filed implementation tree:
            #4326 (umbrella), #4327–#4333 (phases)
        BODY
        comments: []
      )

      expect(local_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-006
    it "requires continuation lines to reach the list item's content indentation" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          - #41
           #42
          1. #43
           #44
          - #45
            #46
          1. #47
             #48
        BODY
        comments: []
      )

      expect(local_deps).to eq(41 => false, 43 => false, 45 => false, 46 => false, 47 => false, 48 => false)
      expect(cross_deps).to eq({})
    end

    # @spec DEPENDENCY-DECLARATIONS-006
    it "measures tab-delimited list item indentation in CommonMark columns" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "## Dependencies\n-\t#41\n  #42\n",
        comments: []
      )

      expect(local_deps).to eq(41 => false)
      expect(cross_deps).to eq({})
    end

    it "uses issue.body when body is not passed explicitly" do
      issue = Data.define(:body).new("Depends on #9043")

      local_deps, cross_deps = described_class.new(issue: issue, comments: [], legacy: true).extract

      expect(local_deps).to eq(9043 => false)
      expect(cross_deps).to eq({})
    end

    it "ignores inline non-dependency phrases while keeping real dependencies" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: "Depends on #9043. Independent of #9044. Not blocked by deployment of #9045.",
        comments: []
      )

      expect(local_deps).to eq(9043 => false)
      expect(cross_deps).to eq({})
    end

    it "ignores non-dependency phrases inside a dependencies section" do
      local_deps, cross_deps = described_class.extract_legacy(
        body: <<~BODY,
          ## Dependencies
          - #9043
          - No dependency on #9044
          - Not blocked by deployment of owner/repo#9045
        BODY
        comments: []
      )

      expect(local_deps).to eq(9043 => false)
      expect(cross_deps).to eq({})
    end
  end
end
