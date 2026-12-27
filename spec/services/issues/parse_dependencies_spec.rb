# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::ParseDependencies do
  # @spec TEST-SUITE-011, TEST-SUITE-017
  include_context "with stable project"


  # Use high github_numbers (9000+) for dependency targets to avoid collisions
  # with FactoryBot's global github_number sequence (which starts at 1 and
  # increments across all tests in the suite).

  describe ".call legacy backfill" do
    it "parses dependencies from a Dependencies section" do
      dep1 = create(:issue, project: project, github_number: 9101)
      dep2 = create(:issue, project: project, github_number: 9102)
      issue = create(:issue, project: project, body: "## Dependencies\n- #9101\n- #9102\n")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dep1, dep2)
    end

    it "parses 'Depends on' inline references" do
      dep = create(:issue, project: project, github_number: 9050)
      issue = create(:issue, project: project, body: "This issue depends on #9050.")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dep)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "ignores a quoted declaration while retaining an actual inline dependency" do
      create(:issue, project: project, github_number: 9051)
      actual = create(:issue, project: project, github_number: 9052)
      issue = create(:issue, project: project,
        body: "The old issue says `Depends on #9051` as an example. This issue depends on #9052.")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(actual)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "does not treat another issue's prerequisites as its own" do
      create(:issue, project: project, github_number: 9053)
      actual = create(:issue, project: project, github_number: 9054)
      issue = create(:issue, project: project,
        body: "Issue #4635 depends on #9053. This issue depends on #9054.")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(actual)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "does not persist #4707's comma-attributed external prerequisite for #5236" do
      issue = create(:issue, project: project, github_number: 5236,
        body: "This setup/save correction does not prove request-level privacy enforcement: the separate verified configuration-loss gap remains #4707, blocked by viamin/agent-harness#557.")

      described_class.call(legacy: true, issue: issue)

      expect(issue.issue_dependencies).to be_empty
    end

    # @spec DEPENDENCY-DECLARATIONS-006, DEPENDENCY-DECLARATIONS-009
    it "ignores another issue's prerequisite when its directive is folded in a list item" do
      body = <<~MARKDOWN
        ## Dependencies
        - Draft because #500
          depends on #41.
      MARKDOWN

      expect(described_class.extract_legacy(body:, current_issue_number: 4981).first).to be_empty
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "does not treat a colon-attributed directive as its own" do
      create(:issue, project: project, github_number: 9053)
      issue = create(:issue, project: project, body: "Issue #4635: depends on #9053")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to be_empty
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "accepts a colon-attributed directive for the current issue" do
      dependency = create(:issue, project: project, github_number: 9061)
      issue = create(:issue, project: project, github_number: 4635, body: "Issue #4635: depends on #9061")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dependency)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "accepts a declaration that explicitly names the current issue" do
      dependency = create(:issue, project: project, github_number: 9060)
      issue = create(:issue, project: project, github_number: 4824,
        body: "Issue #4824 depends on #9060. Issue #4635 depends on #9061.")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dependency)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "ignores another issue being blocked in prose" do
      create(:issue, project: project, github_number: 9058)
      actual = create(:issue, project: project, github_number: 9059)
      issue = create(:issue, project: project,
        body: "Issue #4635 is blocked by #9058. This issue depends on #9059.")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(actual)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "ignores another issue that has been blocked in prose" do
      create(:issue, project: project, github_number: 9058)
      actual = create(:issue, project: project, github_number: 9059)
      issue = create(:issue, project: project,
        body: "Issue #4635 has been blocked by #9058. This issue depends on #9059.")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(actual)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "does not turn a cycle analysis example into the current issue's dependencies" do
      body = <<~MARKDOWN
        ## Required regression case

        The cycle contains #4334 → #4635 → #4604 → #4334. Issue #4604 says
        its validation must precede implementation, yet declares `Depends on #4334`.
        Issue #4635 explicitly depends on #4604; issue #4334 declares `Depends on #4635`.
      MARKDOWN

      expect(described_class.extract_legacy(body:).first).to be_empty
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "keeps dependency examples masked until a real Markdown fence closes" do
      body = <<~MARKDOWN
        ```
        Example ``` is not a closing fence
        Depends on #9058
        ```
        Depends on #9059
      MARKDOWN

      expect(described_class.extract_legacy(body:).first.keys).to eq([ 9059 ])
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "ignores a quoted removal in a later comment" do
      dependency = create(:issue, project: project, github_number: 9055)
      issue = create(:issue, project: project, body: "Depends on #9055")

      described_class.call(legacy: true, issue: issue, comments: [ "Example: `Remove dependency #9055`" ])

      expect(issue.dependencies).to contain_exactly(dependency)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "does not apply another issue's removal to the current issue" do
      dependency = create(:issue, project: project, github_number: 9057)
      issue = create(:issue, project: project, body: "Depends on #9057")

      described_class.call(legacy: true, issue: issue, comments: [ "Issue #4635 no longer depends on #9057." ])

      expect(issue.dependencies).to contain_exactly(dependency)
      expect(described_class.extract_legacy(body: "Issue #4635 no longer depends on #9057.").first).to be_empty
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "does not apply another issue's passive removal to the current issue" do
      dependency = create(:issue, project: project, github_number: 9057)
      issue = create(:issue, project: project, body: "Depends on #9057")

      described_class.call(legacy: true, issue: issue, comments: [ "Issue #4635 has been unblocked by #9057." ])

      expect(issue.dependencies).to contain_exactly(dependency)
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "ignores another issue's deployment prerequisite" do
      create(:issue, project: project, github_number: 9056)
      issue = create(:issue, project: project,
        body: "Issue #4635 awaits deployment of #9056 before closeout.")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to be_empty
    end

    it "parses 'Depends on:' with colon" do
      dep = create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Depends on: #9010")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dep)
    end

    it "parses 'Blocked by' references" do
      dep = create(:issue, project: project, github_number: 9042)
      issue = create(:issue, project: project, body: "Blocked by #9042")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dep)
    end

    it "parses multiple comma-separated references" do
      dep1 = create(:issue, project: project, github_number: 9001)
      dep2 = create(:issue, project: project, github_number: 9002)
      dep3 = create(:issue, project: project, github_number: 9003)
      issue = create(:issue, project: project, body: "Depends on #9001, #9002, #9003")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dep1, dep2, dep3)
    end

    it "ignores references to non-existent issues" do
      issue = create(:issue, project: project, body: "Depends on #9999")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to be_empty
    end

    it "ignores self-references" do
      issue = create(:issue, project: project, github_number: 9005, body: "Depends on #9005")

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to be_empty
    end

    it "records a local dep when a bare #N refers to a PR in the same project" do
      pr = create(:issue, :pull_request, project: project, github_number: 9007)
      issue = create(:issue, project: project, body: "Depends on #9007")

      described_class.call(legacy: true, issue: issue)

      # The dep points at the PR row. ready_for_work evaluates the PR's
      # github_state, so an open PR blocks while a closed/merged PR does not.
      expect(issue.dependencies).to contain_exactly(pr)
    end

    it "does nothing when body is blank and no existing dependencies" do
      issue = create(:issue, project: project, body: nil)

      expect { described_class.call(legacy: true, issue: issue) }.not_to change(IssueDependency, :count)
    end

    it "removes all dependencies when body becomes blank" do
      dep = create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Depends on #9010")

      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to contain_exactly(dep)

      issue.update!(body: nil)
      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to be_empty
    end

    it "removes all dependencies when dependency section is cleared" do
      dep = create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Depends on #9010")

      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to contain_exactly(dep)

      issue.update!(body: "No dependencies anymore")
      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to be_empty
    end

    it "removes stale dependencies when body changes" do
      dep1 = create(:issue, project: project, github_number: 9010)
      dep2 = create(:issue, project: project, github_number: 9020)
      issue = create(:issue, project: project, body: "Depends on #9010, #9020")

      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to contain_exactly(dep1, dep2)

      issue.update!(body: "Depends on #9010")
      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to contain_exactly(dep1)
    end

    # @spec DEPENDENCY-DECLARATIONS-012
    it "does not reverse a Blocks list declaration and removes its stale edge on reparse" do
      exact_body = "## Dependencies\n- Blocks #151 child implementation work.\n"
      expect(described_class.extract_legacy(body: exact_body, current_issue_number: 152).first).to be_empty

      roadmap = create(:issue, project: project, github_number: 9151)
      prerequisite = create(:issue, project: project, github_number: 9153)
      issue = create(:issue, project: project, github_number: 9152,
        body: <<~MARKDOWN)
          ## Dependencies
          - Blocks #9151 child implementation work.
          - Depends on #9153
        MARKDOWN
      create(:issue_dependency, issue: issue, depends_on_issue: roadmap)

      expect(described_class.extract_legacy(body: issue.body, current_issue_number: issue.github_number).first)
        .to eq(9153 => false)
      expect(described_class.call(legacy: true, issue: issue)).to be(true)

      expect(issue.dependencies.reload).to contain_exactly(prerequisite)
      expect(issue.issue_dependencies.sole).to have_attributes(
        declaration_source: "issue_body", declaration_url: issue.github_url
      )
    end

    it "is idempotent" do
      create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Depends on #9010")

      described_class.call(legacy: true, issue: issue)
      expect { described_class.call(legacy: true, issue: issue) }.not_to change(IssueDependency, :count)
    end

    it "skips dependencies that would create a cycle" do
      issue_a = create(:issue, project: project, github_number: 9001)
      issue_b = create(:issue, project: project, github_number: 9002,
                       body: "Depends on #9001")

      described_class.call(legacy: true, issue: issue_b)
      expect(issue_b.dependencies).to contain_exactly(issue_a)

      issue_a.update!(body: "Depends on #9002")
      described_class.call(legacy: true, issue: issue_a)
      expect(issue_a.dependencies.reload).to be_empty
    end

    # @spec DEPENDENCY-DECLARATIONS-008
    it "rejects a cycle introduced by later work in the same parser batch" do
      issue_a = create(:issue, project: project, github_number: 9011, body: "Depends on #9012")
      issue_b = create(:issue, project: project, github_number: 9012, body: "Depends on #9011")
      adjacency = IssueDependency.account_adjacency(project.account)

      described_class.call(legacy: true, issue: issue_a, adjacency: adjacency)
      described_class.call(legacy: true, issue: issue_b, adjacency: adjacency)

      expect(issue_a.dependencies.reload).to contain_exactly(issue_b)
      expect(issue_b.dependencies.reload).to be_empty
    end

    # @spec DEPENDENCY-DECLARATIONS-008
    it "rejects a cycle when a supplied batch adjacency is stale" do
      issue_a = create(:issue, project: project, github_number: 9021, body: "Depends on #9022")
      issue_b = create(:issue, project: project, github_number: 9022)
      create(:issue_dependency, issue: issue_b, depends_on_issue: issue_a)

      described_class.call(legacy: true, issue: issue_a, adjacency: {})

      expect(issue_a.dependencies.reload).to be_empty
    end

    it "parses dependencies from a section followed by another heading" do
      dep = create(:issue, project: project, github_number: 9101)
      create(:issue, project: project, github_number: 9999)
      body = "## Dependencies\n- #9101\n\n## Notes\nSome notes mentioning #9999\n"
      issue = create(:issue, project: project, body: body)

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dep)
    end

    context "when inline text contains non-dependency phrases" do
      it "ignores 'Not blocked by #N' outside a Dependencies section" do
        dep = create(:issue, project: project, github_number: 9101)
        _not_blocked = create(:issue, project: project, github_number: 9102)
        issue = create(:issue, project: project, body: "Depends on #9101. Not blocked by #9102.")

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end

      it "ignores 'Independent of #N' outside a Dependencies section" do
        dep = create(:issue, project: project, github_number: 9101)
        _independent = create(:issue, project: project, github_number: 9102)
        issue = create(:issue, project: project, body: "Depends on #9101. Independent of #9102.")

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end
    end

    context "when a Dependencies section contains non-dependency phrases" do
      it "ignores 'Independent of #N' in a Dependencies section" do
        dep = create(:issue, project: project, github_number: 9101)
        _independent = create(:issue, project: project, github_number: 9102)
        body = "## Dependencies\n- Depends on #9101\n- Independent of #9102\n"
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end

      it "ignores 'Not blocked by #N' in a Dependencies section" do
        dep = create(:issue, project: project, github_number: 9101)
        _not_blocked = create(:issue, project: project, github_number: 9102)
        body = "## Dependencies\n- #9101\n- Not blocked by #9102\n"
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end

      it "ignores 'No dependency on #N' in a Dependencies section" do
        dep = create(:issue, project: project, github_number: 9101)
        _no_dep = create(:issue, project: project, github_number: 9102)
        body = "## Dependencies\n- #9101\n- No dependency on #9102\n"
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end
    end

    it "parses checklist items with issue references" do
      dep = create(:issue, project: project, github_number: 9015)
      body = "## Dependencies\n- [ ] #9015 complete the setup\n"
      issue = create(:issue, project: project, body: body)

      described_class.call(legacy: true, issue: issue)

      expect(issue.dependencies).to contain_exactly(dep)
    end

    context "when child/sub-issue sections contain dependency phrases" do
      it "ignores inline dependency phrases inside sub-issue sections" do
        _dep_target = create(:issue, project: project, github_number: 9016)
        create(:issue, project: project, github_number: 9017)
        create(:issue, project: project, github_number: 9018)
        body = <<~BODY
          ## Implementation Sub-Issues

          - [ ] #9017 — Add feature (depends on #9016)
          - [ ] #9018 — Add tests (depends on #9017)
        BODY
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to be_empty
      end

      it "still parses inline dependencies outside child sections" do
        dep = create(:issue, project: project, github_number: 9019)
        create(:issue, project: project, github_number: 9020)
        body = <<~BODY
          Depends on #9019

          ## Sub-Issues

          - [ ] #9020 — Some work
        BODY
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end

      it "recognizes 'Child Issues', 'Sub-Issues', and 'Subtasks' headings" do
        create(:issue, project: project, github_number: 9021)
        create(:issue, project: project, github_number: 9022)
        create(:issue, project: project, github_number: 9023)

        bodies = [
          "## Child Issues\n- [ ] #9021 (depends on #9022)\n",
          "## Sub-Issues\n- [ ] #9021 (depends on #9022)\n",
          "## Subtasks\n- [ ] #9021 (depends on #9022)\n"
        ]

        bodies.each do |body_text|
          issue = create(:issue, project: project, body: body_text)
          described_class.call(legacy: true, issue: issue)
          expect(issue.dependencies).to be_empty,
            "Expected no dependencies for heading in: #{body_text.inspect}"
        end
      end

      it "does not stop stripping a child section at plain issue-number lines" do
        create(:issue, project: project, github_number: 9024)
        create(:issue, project: project, github_number: 9025)
        body = <<~BODY
          ## Sub-Issues
          - [ ] #9024 initial work
          #9025 follow-up task (depends on #9024)
        BODY
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to be_empty
      end

      it "does not stop stripping a child section inside fenced code blocks" do
        create(:issue, project: project, github_number: 9026)
        body = <<~BODY
          ## Implementation Sub-Issues
          ```text
          # not a heading
          depends on #9026
          ```
        BODY
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to be_empty
      end
    end

    context "with cross-project references" do
      let(:account) { project.account }
      let(:other_project) { create(:project, account: account, owner: "viamin", repo: "agent-harness") }

      it "parses cross-project inline references" do
        dep = create(:issue, project: other_project, github_number: 9031)
        issue = create(:issue, project: project, body: "Depends on viamin/agent-harness#9031")

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end

      it "parses 'Blocked by' with cross-project references" do
        dep = create(:issue, project: other_project, github_number: 9042)
        issue = create(:issue, project: project, body: "Blocked by viamin/agent-harness#9042")

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end

      it "parses mixed local and cross-project references" do
        local_dep = create(:issue, project: project, github_number: 9010)
        cross_dep = create(:issue, project: other_project, github_number: 9031)
        issue = create(:issue, project: project,
                       body: "Depends on #9010, viamin/agent-harness#9031")

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(local_dep, cross_dep)
      end

      it "parses cross-project references in dependency sections" do
        dep = create(:issue, project: other_project, github_number: 9031)
        body = "## Dependencies\n- viamin/agent-harness#9031\n"
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
      end

      # @spec DEPENDENCY-DECLARATIONS-013
      it "preserves existing project bindings when projects share an issue repository" do
        direct_project = create(:project, account: account, owner: "viamin", repo: "paid")
        upstream_project = create(
          :project,
          :upstream_pr_target,
          account: account,
          owner: "fork-owner",
          repo: "paid-fork",
          upstream_full_name: "viamin/paid"
        )
        direct_dep = create(:issue, project: direct_project, github_number: 3)
        upstream_dep = create(:issue, project: upstream_project, github_number: 4)
        issue = create(:issue, project: project, body: "Depends on viamin/paid#3, viamin/paid#4")
        create(:issue_dependency, issue: issue, depends_on_issue: direct_dep)
        create(:issue_dependency, issue: issue, depends_on_issue: upstream_dep)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies.reload).to contain_exactly(direct_dep, upstream_dep)
        expect(issue.issue_dependencies.where.not(depends_on_owner: nil)).to be_empty
      end

      # @spec DEPENDENCY-DECLARATIONS-013
      it "preserves a shared-repository binding when the source project owns that repository" do
        direct_project = create(:project, account: account, owner: "viamin", repo: "paid")
        upstream_project = create(
          :project,
          :upstream_pr_target,
          account: account,
          owner: "fork-owner",
          repo: "paid-fork",
          upstream_full_name: "viamin/paid"
        )
        create(:issue, project: direct_project, github_number: 4)
        upstream_dep = create(:issue, project: upstream_project, github_number: 4)
        issue = create(:issue, project: direct_project, body: "Depends on viamin/paid#4")
        create(:issue_dependency, issue: issue, depends_on_issue: upstream_dep)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies.reload).to contain_exactly(upstream_dep)
      end

      # @spec DEPENDENCY-DECLARATIONS-013
      [ "Depends on #4", "Depends on #4, viamin/paid#4", "Blocked by deployment of #4" ].each do |declaration|
        it "preserves the tracked shared-repository binding for #{declaration}" do
          direct_project = create(:project, account:, owner: "viamin", repo: "paid")
          upstream_project = create(:project, :upstream_pr_target, account:,
            owner: "fork-owner", repo: "paid-fork", upstream_full_name: "viamin/paid")
          create(:issue, project: direct_project, github_number: 4)
          tracked = create(:issue, project: upstream_project, github_number: 4)
          issue = create(:issue, project: direct_project, body: declaration)
          edge = create(:issue_dependency, issue:, depends_on_issue: tracked)

          described_class.call(legacy: true, issue:)

          expect(issue.dependencies.reload).to contain_exactly(tracked)
          expect(edge.reload.requires_deployment?).to eq(declaration.start_with?("Blocked"))
          expect(issue.issue_dependencies.pluck(:id)).to eq([ edge.id ])
        end
      end

      # @spec DEPENDENCY-DECLARATIONS-013
      it "retains local deployment wording beside a qualified shared-repository alias" do
        direct_project = create(:project, account:, owner: "viamin", repo: "paid")
        upstream_project = create(:project, :upstream_pr_target, account:,
          owner: "fork-owner", repo: "paid-fork", upstream_full_name: "viamin/paid")
        create(:issue, project: direct_project, github_number: 4)
        tracked = create(:issue, project: upstream_project, github_number: 4)
        issue = create(:issue, project: direct_project,
          body: "Blocked by deployment of #4\nDepends on viamin/paid#4")
        edge = create(:issue_dependency, issue:, depends_on_issue: tracked)

        local, qualified = described_class.extract_legacy(body: issue.body)
        expect(local).to eq(4 => true)
        expect(qualified).to eq([ "viamin", "paid", 4 ] => false)

        described_class.call(legacy: true, issue:)

        expect(issue.dependencies.reload).to contain_exactly(tracked)
        expect(edge.reload.requires_deployment?).to be(true)
        expect(issue.issue_dependencies.pluck(:id)).to eq([ edge.id ])
      end

      # @spec DEPENDENCY-DECLARATIONS-013
      [ "Depends on #4", "Depends on viamin/paid#4", "Blocked by deployment of #4\nDepends on viamin/paid#4" ].each do |declaration|
        it "retains all existing shared-repository bindings for #{declaration}" do
          direct_project = create(:project, account:, owner: "viamin", repo: "paid")
          upstream_project = create(:project, :upstream_pr_target, account:,
            owner: "fork-owner", repo: "paid-fork", upstream_full_name: "viamin/paid")
          direct = create(:issue, project: direct_project, github_number: 4)
          upstream = create(:issue, project: upstream_project, github_number: 4)
          issue = create(:issue, project: direct_project, body: declaration)
          edges = [ direct, upstream ].map { |target| create(:issue_dependency, issue:, depends_on_issue: target) }

          described_class.call(legacy: true, issue:)

          expect(issue.dependencies.reload).to contain_exactly(direct, upstream)
          expect(issue.issue_dependencies.pluck(:id)).to match_array(edges.map(&:id))
          expect(edges.map { |edge| edge.reload.requires_deployment? }).to eq([ declaration.start_with?("Blocked") ] * 2)
        end
      end

      # @spec DEPENDENCY-DECLARATIONS-005 DEPENDENCY-DECLARATIONS-013
      [ "## Blockers", "### Release gates (v1)" ].each do |heading|
        it "extracts configured #{heading} with the shared section contract" do
          body = "#{heading}\n- Requires #34\n- Awaits deployment of other/repo#35\n\n## Notes\n- #36"

          local, qualified = described_class.extract_legacy(body:, dependency_heading: heading)

          expect(local).to eq(34 => false)
          expect(qualified).to eq([ "other", "repo", 35 ] => true)
        end

        it "preserves code, negative and reverse exclusions under #{heading}" do
          body = "#{heading}\n- Not blocked by #34\n- Blocks #35\n```text\n- #36\n```\n\n## Notes\n- #37"

          expect(described_class.extract_legacy(body:, dependency_heading: heading)).to eq([ {}, {} ])
        end
      end

      it "creates external dependency when project is not synced" do
        issue = create(:issue, project: project,
                       body: "Depends on unknown-org/unknown-repo#9042")

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to be_empty
        ext_dep = issue.issue_dependencies.find_by(depends_on_owner: "unknown-org")
        expect(ext_dep).to be_present
        expect(ext_dep.depends_on_repo).to eq("unknown-repo")
        expect(ext_dep.depends_on_number).to eq(9042)
      end

      it "creates external dependency when issue is not synced" do
        create(:project, account: account, owner: "viamin", repo: "other-repo")
        issue = create(:issue, project: project,
                       body: "Depends on viamin/other-repo#9999")

        described_class.call(legacy: true, issue: issue)

        ext_dep = issue.issue_dependencies.find_by(depends_on_owner: "viamin")
        expect(ext_dep).to be_present
        expect(ext_dep.depends_on_number).to eq(9999)
      end

      it "removes stale external dependencies when body changes" do
        issue = create(:issue, project: project,
                       body: "Depends on unknown-org/unknown-repo#9042")

        described_class.call(legacy: true, issue: issue)
        expect(issue.issue_dependencies.where.not(depends_on_owner: nil).count).to eq(1)

        issue.update!(body: "No dependencies")
        described_class.call(legacy: true, issue: issue)
        expect(issue.issue_dependencies.reload).to be_empty
      end

      it "is idempotent for external dependencies" do
        issue = create(:issue, project: project,
                       body: "Depends on unknown-org/unknown-repo#9042")

        described_class.call(legacy: true, issue: issue)
        expect { described_class.call(legacy: true, issue: issue) }.not_to change(IssueDependency, :count)
      end

      it "normalizes external dependency owner/repo to lowercase" do
        issue = create(:issue, project: project,
                       body: "Depends on Unknown-Org/Unknown-REPO#9042")

        described_class.call(legacy: true, issue: issue)

        ext_dep = issue.issue_dependencies.find_by(depends_on_owner: "unknown-org")
        expect(ext_dep).to be_present
        expect(ext_dep.depends_on_repo).to eq("unknown-repo")
      end

      it "deduplicates external deps with different casing" do
        issue = create(:issue, project: project,
                       body: "Depends on Unknown-Org/Repo#9042")

        described_class.call(legacy: true, issue: issue)
        expect(issue.issue_dependencies.count).to eq(1)

        issue.update!(body: "Depends on unknown-org/repo#9042")
        described_class.call(legacy: true, issue: issue)
        expect(issue.issue_dependencies.count).to eq(1)
      end

      it "ignores cross-project references with issue number zero" do
        issue = create(:issue, project: project,
                       body: "Depends on unknown-org/unknown-repo#0")

        described_class.call(legacy: true, issue: issue)

        expect(issue.issue_dependencies.reload).to be_empty
      end

      it "deduplicates when same issue is referenced as both local and cross-project" do
        dep = create(:issue, project: project, github_number: 9050)
        body = "Depends on #9050, #{project.owner}/#{project.repo}#9050"
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(dep)
        expect(issue.issue_dependencies.count).to eq(1)
      end

      it "skips cross-project dependencies that would create a cycle" do
        cross_issue = create(:issue, project: other_project, github_number: 9001)
        local_issue = create(:issue, project: project, github_number: 9002)

        # cross_issue depends on local_issue
        create(:issue_dependency, issue: cross_issue, depends_on_issue: local_issue)

        # Trying to make local_issue depend on cross_issue would create a cycle
        local_issue.update!(body: "Depends on viamin/agent-harness#9001")
        described_class.call(legacy: true, issue: local_issue)

        expect(local_issue.dependencies.reload).to be_empty
      end

      it "resolves fully-qualified self-references to PRs as local deps" do
        # Regression: "Depends on owner/repo#N" where owner/repo matches the
        # project's own repo and #N is a PR was falling through to the
        # external-dep branch, which blocks unconditionally regardless of
        # the PR's state.
        pr = create(:issue, :pull_request, project: project, github_number: 9099, github_state: "closed")
        issue = create(:issue, project: project,
                       body: "## Depends on\n#{project.owner}/#{project.repo}#9099")

        described_class.call(legacy: true, issue: issue)

        expect(issue.dependencies).to contain_exactly(pr)
        expect(issue.issue_dependencies.where.not(depends_on_owner: nil)).to be_empty
      end

      it "cleans up a stale external dep when re-parsed after the target PR is synced" do
        # Simulates the fleet of existing rows created before this fix:
        # the external dep record exists but the target is actually a local PR.
        pr = create(:issue, :pull_request, project: project, github_number: 9099)
        issue = create(:issue, project: project,
                       body: "## Depends on\n#{project.owner}/#{project.repo}#9099")
        issue.issue_dependencies.create!(
          depends_on_owner: project.owner.downcase,
          depends_on_repo: project.repo.downcase,
          depends_on_number: 9099
        )

        described_class.call(legacy: true, issue: issue)

        # External record gone, replaced by a local dep pointing at the PR row.
        expect(issue.issue_dependencies.where.not(depends_on_owner: nil)).to be_empty
        expect(issue.dependencies.reload).to contain_exactly(pr)
      end
    end
  end

  describe "comment parsing" do
    # @spec AUTO-PICK-QUEUE-015
    it "persists the exact trusted comment as declaration provenance" do
      dep = create(:issue, project: project, github_number: 9049)
      issue = create(:issue, project: project, body: nil)
      comment = GithubClient::CommentNode.new(
        body: "Depends on #9049", html_url: "https://github.com/acme/repo/issues/1#issuecomment-42"
      )

      expect(described_class.call(legacy: true, issue: issue, comments: [ comment ])).to be(true)
      expect(issue.issue_dependencies.sole).to have_attributes(
        depends_on_issue_id: dep.id,
        declaration_source: "issue_comment",
        declaration_url: comment.html_url
      )
      expect(described_class.call(legacy: true, issue: issue, comments: [ comment ])).to be(false)
    end

    it "parses dependencies from comments" do
      dep = create(:issue, project: project, github_number: 9050)
      issue = create(:issue, project: project, body: nil)

      described_class.call(legacy: true, issue: issue, comments: [ "Depends on #9050" ])

      expect(issue.dependencies).to contain_exactly(dep)
    end

    it "merges comment dependencies with body dependencies" do
      dep1 = create(:issue, project: project, github_number: 9010)
      dep2 = create(:issue, project: project, github_number: 9020)
      issue = create(:issue, project: project, body: "Depends on #9010")

      described_class.call(legacy: true, issue: issue, comments: [ "Blocked by #9020" ])

      expect(issue.dependencies).to contain_exactly(dep1, dep2)
    end

    it "parses 'Blocked by' in comments" do
      dep = create(:issue, project: project, github_number: 9042)
      issue = create(:issue, project: project, body: nil)

      described_class.call(legacy: true, issue: issue, comments: [ "Blocked by #9042" ])

      expect(issue.dependencies).to contain_exactly(dep)
    end

    it "handles multiple comments with dependencies" do
      dep1 = create(:issue, project: project, github_number: 9010)
      dep2 = create(:issue, project: project, github_number: 9020)
      issue = create(:issue, project: project, body: nil)

      described_class.call(legacy: true, issue: issue, comments: [
        "Depends on #9010",
        "Also blocked by #9020"
      ])

      expect(issue.dependencies).to contain_exactly(dep1, dep2)
    end

    it "ignores blank comments" do
      issue = create(:issue, project: project, body: nil)

      expect { described_class.call(legacy: true, issue: issue, comments: [ nil, "", "  " ]) }
        .not_to change(IssueDependency, :count)
    end

    it "removes dependencies via 'no longer depends on'" do
      dep1 = create(:issue, project: project, github_number: 9010)
      dep2 = create(:issue, project: project, github_number: 9020)
      issue = create(:issue, project: project, body: "Depends on #9010, #9020")

      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to contain_exactly(dep1, dep2)

      described_class.call(legacy: true, issue: issue, comments: [ "No longer depends on #9020" ])
      expect(issue.dependencies.reload).to contain_exactly(dep1)
    end

    it "removes dependencies via 'no longer blocked by'" do
      dep = create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Blocked by #9010")

      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to contain_exactly(dep)

      described_class.call(legacy: true, issue: issue, comments: [ "No longer blocked by #9010" ])
      expect(issue.dependencies.reload).to be_empty
    end

    it "removes dependencies via 'unblocked by'" do
      dep = create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Blocked by #9010")

      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to contain_exactly(dep)

      described_class.call(legacy: true, issue: issue, comments: [ "Unblocked by #9010" ])
      expect(issue.dependencies.reload).to be_empty
    end

    it "removes dependencies via 'remove dependency'" do
      dep = create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Depends on #9010")

      described_class.call(legacy: true, issue: issue)
      expect(issue.dependencies.reload).to contain_exactly(dep)

      described_class.call(legacy: true, issue: issue, comments: [ "Remove dependency #9010" ])
      expect(issue.dependencies.reload).to be_empty
    end

    # @spec DEPENDENCY-DECLARATIONS-009
    it "applies a removal after another directive in the same clause" do
      retained = create(:issue, project: project, github_number: 9010)
      create(:issue, project: project, github_number: 9011)
      issue = create(:issue, project: project, body: "Depends on #9011")

      described_class.call(legacy: true, issue: issue, comments: [ "Blocked by #9010 remove dependency #9011" ])

      expect(issue.dependencies.reload).to contain_exactly(retained)
    end

    it "removal in comment overrides addition in same comment" do
      create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: nil)

      described_class.call(legacy: true, issue: issue, comments: [
        "Depends on #9010. No longer depends on #9010"
      ])

      expect(issue.dependencies).to be_empty
    end

    it "removal in comment overrides body dependency" do
      create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Depends on #9010")

      described_class.call(legacy: true, issue: issue, comments: [ "No longer depends on #9010" ])

      expect(issue.dependencies).to be_empty
    end

    it "re-adds a dependency removed by an earlier comment" do
      dep = create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Depends on #9010")

      described_class.call(legacy: true, issue: issue, comments: [
        "No longer depends on #9010",
        "Depends on #9010"
      ])

      expect(issue.dependencies).to contain_exactly(dep)
    end

    it "does not affect body-only parsing when comments are empty" do
      dep = create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: "Depends on #9010")

      described_class.call(legacy: true, issue: issue, comments: [])

      expect(issue.dependencies).to contain_exactly(dep)
    end

    it "parses dependency sections in comments" do
      dep = create(:issue, project: project, github_number: 9101)
      issue = create(:issue, project: project, body: nil)

      described_class.call(legacy: true, issue: issue, comments: [ "## Dependencies\n- #9101\n" ])

      expect(issue.dependencies).to contain_exactly(dep)
    end

    context "with cross-repo removal in comments" do
      let(:account) { project.account }
      let(:other_project) { create(:project, account: account, owner: "viamin", repo: "agent-harness") }

      it "removes a cross-repo dependency via comment" do
        dep = create(:issue, project: other_project, github_number: 9031)
        issue = create(:issue, project: project, body: "Depends on viamin/agent-harness#9031")

        described_class.call(legacy: true, issue: issue)
        expect(issue.dependencies.reload).to contain_exactly(dep)

        described_class.call(legacy: true, issue: issue, comments: [ "No longer depends on viamin/agent-harness#9031" ])
        expect(issue.dependencies.reload).to be_empty
      end

      it "removes a cross-repo external dependency via comment" do
        issue = create(:issue, project: project,
                       body: "Depends on unknown-org/unknown-repo#9042")

        described_class.call(legacy: true, issue: issue)
        expect(issue.issue_dependencies.where.not(depends_on_owner: nil).count).to eq(1)

        described_class.call(legacy: true, issue: issue,
                             comments: [ "Remove dependency unknown-org/unknown-repo#9042" ])
        expect(issue.issue_dependencies.reload).to be_empty
      end

      it "cross-repo removal in same comment overrides addition" do
        create(:issue, project: other_project, github_number: 9031)
        issue = create(:issue, project: project, body: nil)

        described_class.call(legacy: true, issue: issue, comments: [
          "Depends on viamin/agent-harness#9031. No longer depends on viamin/agent-harness#9031"
        ])

        expect(issue.dependencies).to be_empty
      end

      it "re-adds a cross-repo dependency removed by an earlier comment" do
        dep = create(:issue, project: other_project, github_number: 9031)
        issue = create(:issue, project: project,
                       body: "Depends on viamin/agent-harness#9031")

        described_class.call(legacy: true, issue: issue, comments: [
          "No longer depends on viamin/agent-harness#9031",
          "Depends on viamin/agent-harness#9031"
        ])

        expect(issue.dependencies).to contain_exactly(dep)
      end
    end

    it "is idempotent with comments" do
      create(:issue, project: project, github_number: 9010)
      issue = create(:issue, project: project, body: nil)

      described_class.call(legacy: true, issue: issue, comments: [ "Depends on #9010" ])
      expect { described_class.call(legacy: true, issue: issue, comments: [ "Depends on #9010" ]) }
        .not_to change(IssueDependency, :count)
    end

    describe "deployment-blocked dependencies" do
      it "parses 'Awaits deployment of #N' as requires_deployment" do
        pr = create(:issue, :pull_request, project: project, github_number: 9201)
        issue = create(:issue, project: project, body: "Awaits deployment of #9201")

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep).to be_present
        expect(dep.requires_deployment).to be true
      end

      it "parses 'Depends on deployment of #N' as requires_deployment" do
        pr = create(:issue, :pull_request, project: project, github_number: 9202)
        issue = create(:issue, project: project, body: "This PR depends on deployment of #9202 before merging.")

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep).to be_present
        expect(dep.requires_deployment).to be true
      end

      it "parses 'Blocked by deployment of #N' as requires_deployment" do
        pr = create(:issue, :pull_request, project: project, github_number: 9203)
        issue = create(:issue, project: project, body: "Blocked by deployment of #9203.")

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep).to be_present
        expect(dep.requires_deployment).to be true
      end

      it "parses cross-repo deployment refs as requires_deployment" do
        account = create(:account)
        project_a = create(:project, account: account, owner: "viamin", repo: "repo-a")
        project_b = create(:project, account: account, owner: "viamin", repo: "repo-b")
        pr = create(:issue, :pull_request, project: project_b, github_number: 31)
        issue = create(:issue, project: project_a, body: "Awaits deployment of viamin/repo-b#31.")

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep).to be_present
        expect(dep.requires_deployment).to be true
      end

      it "persists requires_deployment on external (unresolvable) refs" do
        issue = create(:issue, project: project, body: "Awaits deployment of someoneelse/elsewhere#88.")

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_owner: "someoneelse")
        expect(dep).to be_present
        expect(dep.requires_deployment).to be true
      end

      it "treats a plain 'Depends on #N' as a non-deployment dep" do
        pr = create(:issue, :pull_request, project: project, github_number: 9205)
        issue = create(:issue, project: project, body: "Depends on #9205")

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep).to be_present
        expect(dep.requires_deployment).to be false
      end

      it "parses a ## Dependencies section list item with 'Deployment of #N' as deployment-flagged" do
        pr = create(:issue, :pull_request, project: project, github_number: 9206)
        plain = create(:issue, project: project, github_number: 9207)
        issue = create(:issue, project: project, body: <<~MD)
          ## Dependencies
          - Deployment of #9206
          - #9207
        MD

        described_class.call(legacy: true, issue: issue)

        deployment_dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        plain_dep = issue.issue_dependencies.find_by(depends_on_issue_id: plain.id)

        expect(deployment_dep.requires_deployment).to be true
        expect(plain_dep.requires_deployment).to be false
      end

      it "treats a ref mentioned both with and without deployment wording as deployment-flagged" do
        pr = create(:issue, :pull_request, project: project, github_number: 9208)
        issue = create(:issue, project: project, body: "Depends on #9208. Also awaits deployment of #9208.")

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep.requires_deployment).to be true
      end

      it "promotes an existing non-deployment dep when a later comment uses deployment wording" do
        pr = create(:issue, :pull_request, project: project, github_number: 9209)
        issue = create(:issue, project: project, body: "Depends on #9209")

        described_class.call(legacy: true, issue: issue)
        expect(issue.issue_dependencies.find_by(depends_on_issue_id: pr.id).requires_deployment).to be false

        described_class.call(legacy: true, issue: issue, comments: [ "Actually, this awaits deployment of #9209." ])
        expect(issue.issue_dependencies.find_by(depends_on_issue_id: pr.id).requires_deployment).to be true
      end

      it "resets the deployment flag when a ref is removed and re-added as a plain dep" do
        pr = create(:issue, :pull_request, project: project, github_number: 9210)
        issue = create(:issue, project: project, body: "Awaits deployment of #9210")

        described_class.call(legacy: true, issue: issue)
        expect(issue.issue_dependencies.find_by(depends_on_issue_id: pr.id).requires_deployment).to be true

        described_class.call(legacy: true, issue: issue, comments: [
          "No longer awaits deployment of #9210",
          "Depends on #9210"
        ])

        expect(issue.issue_dependencies.find_by(depends_on_issue_id: pr.id).requires_deployment).to be false
      end

      it "accepts 'No longer blocked by deployment of #N' as removal" do
        pr = create(:issue, :pull_request, project: project, github_number: 9211)
        issue = create(:issue, project: project, body: "Blocked by deployment of #9211")

        described_class.call(legacy: true, issue: issue)
        expect(issue.dependencies).to contain_exactly(pr)

        described_class.call(legacy: true, issue: issue, comments: [ "No longer blocked by deployment of #9211" ])
        expect(issue.reload.dependencies).to be_empty
      end

      it "promotes a freshly-created local dep when a self-repo cross-ref flags deployment" do
        # Body mixes a plain local ref with a self-repo cross-ref that carries
        # deployment wording. Both resolve to the same local issue; the
        # deployment flag from the cross-ref must stick.
        pr = create(:issue, :pull_request, project: project, github_number: 9212)
        body = <<~MD
          ## Dependencies
          - Depends on #9212
          - Blocked by deployment of #{project.owner}/#{project.repo}#9212
        MD
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep).to be_present
        expect(dep.requires_deployment).to be true
      end

      it "preserves deployment flag when a local deployment ref is paired with a plain self-repo cross-ref" do
        # Inverse of the preceding test: body has a local deployment ref AND a
        # plain self-repo cross-ref to the same issue. The plain cross-ref must
        # not silently downgrade the deployment flag set by the local ref.
        pr = create(:issue, :pull_request, project: project, github_number: 9213)
        body = <<~MD
          Awaits deployment of #9213
          Depends on #{project.owner}/#{project.repo}#9213
        MD
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep).to be_present
        expect(dep.requires_deployment).to be true
      end

      it "preserves deployment flag on re-parse when plain self-repo cross-ref is present" do
        # Same scenario on re-parse: the dep already exists with
        # requires_deployment=true; a plain self-repo cross-ref in the body
        # must not downgrade it via the current_local_by_id branch.
        pr = create(:issue, :pull_request, project: project, github_number: 9214)
        body = <<~MD
          Awaits deployment of #9214
          Depends on #{project.owner}/#{project.repo}#9214
        MD
        issue = create(:issue, project: project, body: body)

        described_class.call(legacy: true, issue: issue)
        described_class.call(legacy: true, issue: issue)

        dep = issue.issue_dependencies.find_by(depends_on_issue_id: pr.id)
        expect(dep).to be_present
        expect(dep.requires_deployment).to be true
      end
    end
  end

  describe "missing issue backfill" do
    it "enqueues DependencyBackfillJob when a local dependency references an issue not in the database" do
      issue = create(:issue, project: project, body: "Depends on #99999")

      allow(DependencyBackfillJob).to receive(:perform_later)

      described_class.call(legacy: true, issue: issue)

      expect(DependencyBackfillJob).to have_received(:perform_later).with(project.id, [ 99999 ])
    end

    it "does not enqueue backfill when all local dependencies exist in the database" do
      dep = create(:issue, project: project, github_number: 100)
      issue = create(:issue, project: project, body: "Depends on ##{dep.github_number}")

      allow(DependencyBackfillJob).to receive(:perform_later)

      described_class.call(legacy: true, issue: issue)

      expect(DependencyBackfillJob).not_to have_received(:perform_later)
    end
  end

  describe "automatic cycle analysis after a dependency change" do
    # @spec AUTO-PICK-QUEUE-025
    it "offers detected cycles to the automatic start after a changed dependency graph" do
      owner = create(:user, :owner, account: project.account)
      create(:runner, user: owner, enabled_for_agent_runs: true)
      delegate_repair(project, selected_by: owner)
      create_cycle_issues
      cycle = Issues::DependencyCycles.call(account: project.account).sole
      unrelated = create(:issue, project: project, github_number: 9321)
      changed = create(:issue, project: project, body: "Depends on ##{unrelated.github_number}")

      expect { described_class.call(legacy: true, issue: changed) }.to change(AgentRun, :count).by(1)

      run = AgentRun.find_by(goal: AgentRun::CYCLE_ANALYSIS_GOAL)
      expect(run).to have_attributes(trigger_type: "automatic", initiating_user: owner)
      expect(run.external_metadata.fetch(CycleAnalyses::METADATA_KEY).fetch("occurrence")).to eq(cycle.occurrence)
    end

    it "does not schedule an automatic analysis when policy does not delegate" do
      create_cycle_issues
      unrelated = create(:issue, project: project, github_number: 9322)
      changed = create(:issue, project: project, body: "Depends on ##{unrelated.github_number}")

      expect { described_class.call(legacy: true, issue: changed) }.not_to change(AgentRun, :count)
    end

    def delegate_repair(project, selected_by:)
      FeatureFlags.enable!(:automation_phases, project: project)
      FeatureFlags.enable!(:project_delegation, project: project)
      project.update!(Automation::PhaseSettings::SETTINGS_KEY => {
        Automation::PhaseSettings::PHASES_KEY => { Automation::Phases::CODING => true }
      })
      create(:project_delegation_posture, project: project,
        level: ProjectDelegation::Posture::BOUNDED_DELIVERY, selected_by: selected_by)
    end

    def create_cycle_issues
      first = create(:issue, project: project, github_state: "open")
      second = create(:issue, project: project, github_state: "open")
      create_legacy_issue_dependency(issue: first, depends_on_issue: second)
      create_legacy_issue_dependency(issue: second, depends_on_issue: first)
    end
  end
end
