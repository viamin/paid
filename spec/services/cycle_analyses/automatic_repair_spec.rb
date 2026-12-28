# frozen_string_literal: true

require "rails_helper"

RSpec.describe CycleAnalyses::AutomaticRepair do
  # @spec AUTO-PICK-QUEUE-019
  it "removes one uniquely matched section-list declaration for target #999 when legacy provenance is absent" do
    _user, cycle, run = cycle_run(first_github_number: 999, second_github_number: 1000)
    edge = edge_targeting(cycle, 999)
    source = Issue.find(edge.from_id)
    target = Issue.find(edge.to_id)
    expect([ source.github_number, target.github_number ]).to eq([ 1000, 999 ])
    client = instance_double(GithubClient)
    live = { body: bounded_dependency_fixture("## Dependencies\n- ##{target.github_number}\n\nKeep this text.") }
    allow(client).to receive_messages(issue: live, issue_comments: [])
    allow(client).to receive(:update_issue)
    result = described_class.call(agent_run: run, recommendation: recommendation(run, edge_id: edge.id), client_resolver: ->(_) { client })

    expect(result).to include("status" => "pending_sync", "changed_edge_ids" => [ edge.id ])
    expect(client).to have_received(:update_issue).with(source.project.full_name, source.github_number,
      body: bounded_dependency_fixture("## Dependencies\n\nKeep this text.", empty: true))
  end

  # @spec AUTO-PICK-QUEUE-019
  it "removes an inline declaration attributed to the source issue" do
    _user, cycle, run = cycle_run
    edge = cycle.effective_edges.first
    source = Issue.find(edge.from_id)
    target = Issue.find(edge.to_id)
    client = instance_double(GithubClient)
    live = { body: ProjectConventions::IssueDependencies.block(lines: [ "Acceptance of ##{target.github_number}" ]) }
    allow(client).to receive_messages(issue: live, issue_comments: [])
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "pending_sync", "changed_edge_ids" => [ edge.id ])
    expect(client).to have_received(:update_issue).with(source.project.full_name, source.github_number, body: ProjectConventions::IssueDependencies.block(lines: []))
  end

  # @spec AUTO-PICK-QUEUE-019
  it "removes a uniquely matched declaration from its trusted source comment" do
    _user, cycle, run = cycle_run
    edge = cycle.effective_edges.first
    source = Issue.find(edge.from_id)
    target = Issue.find(edge.to_id)
    comment_url = "https://github.com/#{source.project.full_name}/issues/#{source.github_number}#issuecomment-42"
    IssueDependency.find(edge.id).update_columns(declaration_source: "issue_comment", declaration_url: comment_url)
    comment = Struct.new(:id, :body, :html_url, :user, keyword_init: true).new(
      id: 42, body: bounded_dependency_fixture("Depends on ##{target.github_number}\n"), html_url: comment_url,
      user: GithubClient::CommentAuthor.new(login: "viamin")
    )
    client = instance_double(GithubClient)
    allow(client).to receive(:issue_comments).and_return([ comment ])
    allow(client).to receive(:update_comment)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "pending_sync", "changed_edge_ids" => [ edge.id ])
    expect(client).to have_received(:update_comment).with(source.project.full_name, 42, ProjectConventions::IssueDependencies.block(lines: [ "Remove dependency ##{target.github_number}" ]))
  end

  # @spec AUTO-PICK-QUEUE-019
  it "requires operator action when quiet mode suppresses the comment write" do
    _user, cycle, run = cycle_run
    edge = cycle.effective_edges.first
    source = Issue.find(edge.from_id)
    source.project.update!(quiet_mode: true)
    target = Issue.find(edge.to_id)
    comment_url = "https://github.com/#{source.project.full_name}/issues/#{source.github_number}#issuecomment-42"
    IssueDependency.find(edge.id).update_columns(declaration_source: "issue_comment", declaration_url: comment_url)
    comment = Struct.new(:id, :body, :html_url, :user, keyword_init: true).new(
      id: 42, body: bounded_dependency_fixture("Depends on ##{target.github_number}\n"), html_url: comment_url,
      user: GithubClient::CommentAuthor.new(login: "viamin")
    )
    client = instance_double(GithubClient, issue_comments: [ comment ])
    allow(client).to receive(:update_comment)
    quiet_client = GithubClient::CommentSuppressing.new(client)

    result = described_class.call(agent_run: run, recommendation: recommendation(run),
      client_resolver: ->(_) { quiet_client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "github_comment_write_suppressed",
      "changed_edge_ids" => [])
    expect(client).not_to have_received(:update_comment)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "removes a uniquely matched cross-project declaration from the issue body" do
    _user, cycle, run = cycle_run
    edge = cycle.effective_edges.first
    source = Issue.find(edge.from_id)
    target = Issue.find(edge.to_id)
    client = instance_double(GithubClient)
    live = { body: bounded_dependency_fixture("Depends on #{target.project.full_name}##{target.github_number}\n") }
    allow(client).to receive_messages(issue: live, issue_comments: [])
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "pending_sync", "changed_edge_ids" => [ edge.id ])
    expect(client).to have_received(:update_issue).with(source.project.full_name, source.github_number, body: ProjectConventions::IssueDependencies.block(lines: []))
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not treat an excluded-section phrase as the live declaration" do
    _user, cycle, run = cycle_run
    edge = cycle.effective_edges.first
    source = Issue.find(edge.from_id)
    target = Issue.find(edge.to_id)
    client = instance_double(GithubClient)
    live = { body: bounded_dependency_fixture("## Child Issues\n- #999 — Depends on ##{target.github_number} sequencing note\n\n## Dependencies\n- ##{target.github_number}\n") }
    allow(client).to receive_messages(issue: live, issue_comments: [])
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "pending_sync")
    expect(client).to have_received(:update_issue).with(source.project.full_name, source.github_number,
      body: bounded_dependency_fixture("## Child Issues\n- #999 — Depends on ##{target.github_number} sequencing note\n\n## Dependencies\n", empty: true))
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write when the live declaration is ambiguous or changed" do
    _user, cycle, run = cycle_run
    target = Issue.find(cycle.effective_edges.first.to_id)
    client = instance_double(GithubClient, issue: { body: bounded_dependency_fixture("Depends on ##{target.github_number}\nDepends on ##{target.github_number}") })
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "live_declaration_ambiguous")
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write when unprovenanced matching declarations occur in the body and a trusted comment" do
    _user, cycle, run = cycle_run
    source = Issue.find(cycle.effective_edges.first.from_id)
    target = Issue.find(cycle.effective_edges.first.to_id)
    comment = Struct.new(:id, :body, :html_url, :user, keyword_init: true).new(
      id: 42, body: bounded_dependency_fixture("Depends on ##{target.github_number}\n"),
      html_url: "https://github.com/#{source.project.full_name}/issues/#{source.github_number}#issuecomment-42",
      user: GithubClient::CommentAuthor.new(login: "viamin")
    )
    client = instance_double(GithubClient, issue: { body: bounded_dependency_fixture("Depends on ##{target.github_number}\n") }, issue_comments: [ comment ])
    allow(client).to receive(:update_issue)
    allow(client).to receive(:update_comment)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "live_declaration_ambiguous")
    expect(client).not_to have_received(:update_issue)
    expect(client).not_to have_received(:update_comment)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write when a trusted comment duplicates an unprovenanced body declaration before the write" do
    _user, cycle, run = cycle_run
    source = Issue.find(cycle.effective_edges.first.from_id)
    target = Issue.find(cycle.effective_edges.first.to_id)
    comment = Struct.new(:id, :body, :html_url, :user, keyword_init: true).new(
      id: 42, body: bounded_dependency_fixture("Depends on ##{target.github_number}\n"),
      html_url: "https://github.com/#{source.project.full_name}/issues/#{source.github_number}#issuecomment-42",
      user: GithubClient::CommentAuthor.new(login: "viamin")
    )
    client = instance_double(GithubClient, issue: { body: bounded_dependency_fixture("Depends on ##{target.github_number}\n") })
    allow(client).to receive(:issue_comments).and_return([], [ comment ])
    allow(client).to receive(:update_issue)
    allow(client).to receive(:update_comment)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "live_declaration_ambiguous")
    expect(client).not_to have_received(:update_issue)
    expect(client).not_to have_received(:update_comment)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write when one carrier line declares the target twice" do
    _user, cycle, run = cycle_run
    target = Issue.find(cycle.effective_edges.first.to_id)
    client = instance_double(GithubClient, issue: { body: bounded_dependency_fixture("Depends on ##{target.github_number}, ##{target.github_number}\n") })
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "live_declaration_ambiguous")
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not treat an unbounded inline reference as a removable declaration" do
    _user, cycle, run = cycle_run
    target = Issue.find(cycle.effective_edges.first.to_id)
    body = "Depends on ##{target.github_number} because its API must land first\n"
    client = instance_double(GithubClient, issue: { body: body }, issue_comments: [])
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "live_declaration_missing")
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not edit a comment when an unprovenanced body declaration cannot be removed safely" do
    _user, cycle, run = cycle_run
    source = Issue.find(cycle.effective_edges.first.from_id)
    target = Issue.find(cycle.effective_edges.first.to_id)
    comment = Struct.new(:id, :body, :html_url, :user, keyword_init: true).new(
      id: 42, body: bounded_dependency_fixture("Depends on ##{target.github_number}\n"),
      html_url: "https://github.com/#{source.project.full_name}/issues/#{source.github_number}#issuecomment-42",
      user: GithubClient::CommentAuthor.new(login: "viamin")
    )
    client = instance_double(GithubClient,
      issue: { body: ProjectConventions::IssueDependencies.block(lines: [ "Acceptance of ##{target.github_number} because its API must land first" ]) }, issue_comments: [ comment ])
    allow(client).to receive(:update_comment)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "dependency_declaration_invalid")
    expect(client).not_to have_received(:update_comment)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "reports a nonmatching live declaration as missing when the target is #999" do
    _user, cycle, run = cycle_run(first_github_number: 999, second_github_number: 1000)
    edge = edge_targeting(cycle, 999)
    target = Issue.find(edge.to_id)
    expect(target.github_number).to eq(999)
    different_issue_number = target.github_number - 1
    expect(different_issue_number).not_to eq(target.github_number)
    client = instance_double(GithubClient, issue: { body: bounded_dependency_fixture("## Dependencies\n- ##{different_issue_number}") })
    allow(client).to receive(:issue_comments).and_return([])
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run, edge_id: edge.id), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "live_declaration_missing")
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "recomputes the removal when the body changes between the read and the write" do
    _user, cycle, run = cycle_run
    edge = cycle.effective_edges.first
    source = Issue.find(edge.from_id)
    target = Issue.find(edge.to_id)
    client = instance_double(GithubClient)
    allow(client).to receive(:issue).and_return(
      { body: bounded_dependency_fixture("## Dependencies\n- ##{target.github_number}\n") },
      { body: bounded_dependency_fixture("Human note.\n\n## Dependencies\n- ##{target.github_number}\n") }
    )
    allow(client).to receive(:issue_comments).and_return([])
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "pending_sync", "changed_edge_ids" => [ edge.id ])
    expect(client).to have_received(:update_issue).with(source.project.full_name, source.github_number,
      body: bounded_dependency_fixture("Human note.\n\n## Dependencies\n", empty: true))
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write when a changed second read no longer carries the declaration" do
    _user, cycle, run = cycle_run
    target = Issue.find(cycle.effective_edges.first.to_id)
    client = instance_double(GithubClient)
    allow(client).to receive(:issue).and_return(
      { body: bounded_dependency_fixture("## Dependencies\n- ##{target.github_number}\n") },
      { body: "Human edit removed the declaration.\n" }
    )
    allow(client).to receive(:issue_comments).and_return([])
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "live_declaration_missing")
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write when a changed second read makes the declaration ambiguous" do
    _user, cycle, run = cycle_run
    target = Issue.find(cycle.effective_edges.first.to_id)
    client = instance_double(GithubClient)
    allow(client).to receive(:issue).and_return(
      { body: bounded_dependency_fixture("## Dependencies\n- ##{target.github_number}\n") },
      { body: bounded_dependency_fixture("Depends on ##{target.github_number}\nDepends on ##{target.github_number}\n") }
    )
    allow(client).to receive(:issue_comments).and_return([])
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "live_declaration_ambiguous")
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write when the expected resulting edges differ from the live cycle" do
    _user, _cycle, run = cycle_run
    client = instance_double(GithubClient)
    allow(client).to receive(:update_issue)
    mismatched = recommendation(run).deep_dup
    mismatched.fetch("candidates").first.fetch("resulting_graph")["edges"] = []

    result = described_class.call(agent_run: run, recommendation: mismatched, client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "resulting_graph_changed")
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write for competing candidates or conflicting intent" do
    _user, _cycle, run = cycle_run
    client = instance_double(GithubClient)
    allow(client).to receive(:update_issue)
    conflicting = recommendation(run).deep_dup
    conflicting.fetch("candidates").first["missing_or_conflicting_intent"] = [ "Owner direction conflicts." ]

    result = described_class.call(agent_run: run, recommendation: conflicting, client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "not_obvious")
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "does not write when a snapshotted project is no longer available for authorization" do
    _user, _cycle, run = cycle_run
    metadata = run.external_metadata.deep_dup
    metadata.fetch(CycleAnalyses::METADATA_KEY).fetch("project_ids") << -1
    run.update!(external_metadata: metadata)
    client = instance_double(GithubClient)
    allow(client).to receive(:update_issue)

    result = described_class.call(agent_run: run, recommendation: recommendation(run), client_resolver: ->(_) { client })

    expect(result).to include("status" => "needs_operator_action", "reason" => "unauthorized")
    expect(client).not_to have_received(:update_issue)
  end

  def cycle_run(first_github_number: nil, second_github_number: nil)
    user = create(:user)
    project = create(:project, account: user.account, created_by: user)
    first = create(:issue, project:, github_state: "open", **{ github_number: first_github_number }.compact)
    second = create(:issue, project:, github_state: "open", **{ github_number: second_github_number }.compact)
    create_legacy_issue_dependency(issue: first, depends_on_issue: second)
    create_legacy_issue_dependency(issue: second, depends_on_issue: first)
    cycle = Issues::DependencyCycles.call(account: user.account).sole
    run = create(:agent_run, project:, initiating_user: user, status: "running", goal: AgentRun::CYCLE_ANALYSIS_GOAL,
      external_metadata: { CycleAnalyses::METADATA_KEY => CycleAnalyses::Snapshot.call(cycle:) })
    [ user, cycle, run ]
  end

  def edge_targeting(cycle, github_number)
    target = cycle.issues.find { |issue| issue.github_number == github_number }
    cycle.effective_edges.find { |edge| edge.to_id == target.id }
  end

  def recommendation(run, edge_id: nil)
    snapshot = run.external_metadata.fetch(CycleAnalyses::METADATA_KEY)
    edges = snapshot.fetch("effective_edges")
    removed = edge_id ? edges.find { |edge| edge.fetch("id") == edge_id } : edges.first
    {
      "summary" => "The first declaration is obsolete.",
      "candidates" => [ {
        "declaration_changes" => [ { "edge_id" => removed.fetch("id"), "action" => "remove" } ],
        "evidence" => [ "The dependency contradicts the ordered implementation plan." ],
        "tradeoffs" => [ "The source issue may proceed." ],
        "missing_or_conflicting_intent" => [],
        "resulting_graph" => { "issue_ids" => snapshot.fetch("issues").pluck("id"),
          "edges" => edges.reject { |edge| edge.fetch("id") == removed.fetch("id") }
            .map { |edge| edge.slice("from_issue_id", "to_issue_id") } },
        "acyclic" => true
      } ]
    }
  end
end
