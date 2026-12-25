# frozen_string_literal: true

require "rails_helper"

RSpec.describe Development::PgHeroOverview::IssueFiler do
  let(:account) { create(:account) }
  let(:project) { create(:project, account: account, owner: "viamin", repo: "paid", allowed_github_usernames: [ "viamin" ]) }
  let(:client) { instance_double(GithubClient) }
  let(:filer) do
    described_class.new(project: project, client: client,
      dashboard_base_url: "http://localhost:3000", now: -> { Time.utc(2026, 11, 21, 12) })
  end
  let(:expected_labels) do
    [ Development::PgHeroOverview::IssueFiler::LABEL, project.generated_label_name, project.automation_label_name ].uniq
  end
  let(:created_bodies) { [] }
  let(:repair_callbacks) { [] }

  def finding(type: :invalid_index, key: "invalid_index/public/idx_broken", observed: { table: "public.issues" }, category: :indexes, persistence_required: false)
    Development::PgHeroOverview::Finding.new(
      type: type, key: key, title: "Finding #{key}",
      observed: observed, observed_at: Time.utc(2026, 11, 21, 12),
      database: "primary", persistence_required: persistence_required, category: category
    )
  end

  def row_for(finding, **attributes)
    PgHeroOverviewFinding.create!(
      project: project, database: finding.database, finding_key: finding.key, finding_type: finding.type.to_s,
      first_seen_at: 2.days.ago, last_seen_at: 1.hour.ago, consecutive_observations: 3, **attributes
    )
  end

  def github_issue(number:, body: "", state: "open")
    Struct.new(:number, :body, :state, :title, :user).new(number, body, state, "PgHero repair", Struct.new(:login).new("viamin"))
  end

  def legacy_body(finding)
    "<!-- pghero-overview-finding: #{finding.identity} -->\nAuthored investigation."
  end

  def fail_next_resolution_checkpoint_for(repair, resolved:)
    failed = false
    callback = proc do
      change = changes_to_save["resolved_at"]
      next unless id == repair.id && change && change.last.present? == resolved && !failed

      failed = true
      raise ActiveRecord::StatementInvalid, "checkpoint failure"
    end
    PgHeroOverviewRepair.set_callback(:update, :before, callback)
    repair_callbacks << callback
  end

  before do
    # These lifecycle cases receive independent repairs from the external assessor.
    allow(Llm::Request).to receive(:call) do |prompt:, **|
      input = JSON.parse(prompt.split("BEGIN UNTRUSTED JSON EVIDENCE\n", 2).last
        .split("\nEND UNTRUSTED JSON EVIDENCE", 2).first)
      assessment = { "repairs" => input.fetch("findings").map do |finding|
        { "title" => finding.fetch("title"), "instructions" => "Investigate and verify this repair",
          "rationale" => "Independent repair", "evidence" => "Catalog evidence",
          "publication_ready" => true, "missing_evidence" => [],
          "finding_keys" => [ finding.fetch("identity") ], "owner_issue_number" => nil, "owner_pr_number" => nil }
      end, "deferred" => [] }
      Struct.new(:output).new(JSON.generate(assessment))
    end
    allow(client).to receive(:create_issue) do |repo, title:, body:, labels:|
      created_bodies << body
      github_issue(number: 50 + created_bodies.size, body: body)
    end
    allow(client).to receive(:update_issue) { |repo, number, **| github_issue(number: number) }
    allow(client).to receive_messages(all_issues: [], add_comment: nil)
    allow(client).to receive(:issue) do |_, number|
      github_issue(number: number, state: "closed", body: "<!-- pghero-overview-finding: primary/invalid_index/public/idx_broken -->")
    end
  end

  after do
    repair_callbacks.each { |callback| PgHeroOverviewRepair.skip_callback(:update, :before, callback) }
  end

  # @spec RAILS-CONTROL-PLANE-042
  context "with saved publication work" do
    let(:publication_now) { Time.utc(2026, 11, 30) }
    let!(:publication_issues) do
      3.times.map do |index|
        item = finding(key: "invalid_index/public/batch_#{index}")
        repair = PgHeroOverviewRepair.create!(project: project, database: "primary",
          repair_key: "batch_#{index}", title: "Batch #{index}", managed_issue: true, github_issue_number: 100 + index)
        row_for(item, repair: repair, github_issue_number: 100 + index,
          observation: item.to_h.as_json, resolved_at: publication_now, last_seen_at: publication_now)
        github_issue(number: 100 + index, body: "<!-- pghero-overview-repair: batch_#{index} -->")
      end
    end

    before do
      allow(client).to receive(:all_issues) { publication_issues }
      allow(client).to receive(:update_issue) do |_, number, **attributes|
        issue = publication_issues.find { |record| record.number == number }
        attributes.each { |key, value| issue.public_send("#{key}=", value) }
        issue
      end
    end

    def publisher(**options)
      described_class.new(project: project, client: client, now: -> { publication_now }, **options)
    end

    it "closes bounded batches and resumes without advancing observation continuity" do
      original = PgHeroOverviewFinding.where(project: project).pluck(:id, :consecutive_observations, :last_seen_at)
      expect(Llm::Request).not_to receive(:call)

      first = publisher(publication_limit: 1).resume
      expect(first.closed).to eq(1)
      expect(first.pending_repairs).to eq(2)
      expect(publisher(publication_limit: 1).resume.closed).to eq(1)
      last = publisher(publication_limit: 1).resume
      expect(last.closed).to eq(1)
      expect(last.pending_repairs).to eq(0)
      expect(publication_issues.map(&:state)).to all(eq("closed"))
      expect(PgHeroOverviewFinding.where(project: project).pluck(:id, :consecutive_observations, :last_seen_at)).to eq(original)
      expect(client).not_to have_received(:create_issue)
    end

    it "stops before publishing when its elapsed-time budget expires" do
      result = publisher(publication_deadline: 10, clock: -> { 10 }).resume

      expect(result.pending_repairs).to eq(3)
      expect(client).not_to have_received(:update_issue)
    end

    it "stops between repairs when publication consumes the remaining time budget" do
      ticks = [ 0, 10 ]
      result = publisher(publication_deadline: 10, clock: -> { ticks.shift || 10 }).resume

      expect(result.closed).to eq(1)
      expect(result.pending_repairs).to eq(2)
    end

    it "rotates updates ahead of a recently updated owner" do
      PgHeroOverviewFinding.where(project: project).update_all(resolved_at: nil)
      publisher(publication_limit: 1).resume
      first = PgHeroOverviewFinding.find_by!(project: project, github_issue_number: 100)
      first.update!(observation: first.observation.merge("observed" => { "changed" => true }))

      publisher(publication_limit: 1).resume

      expect(client).to have_received(:update_issue).with(anything, 100, body: anything).once
      expect(client).to have_received(:update_issue).with(anything, 101, body: anything).once
    end

    it "retains trust checks when publishing saved resolutions" do
      publication_issues.first.user.login = "untrusted-user"

      publisher.resume

      expect(publication_issues.first.state).to eq("open")
      expect(client).not_to have_received(:update_issue).with(anything, 100, anything)
    end

    it "retains a completed repair when a later GitHub write fails" do
      allow(client).to receive(:update_issue).with(anything, 101, state: "closed", body: anything)
        .and_raise(GithubClient::Error, "later failure")

      expect { publisher.resume }.to raise_error(GithubClient::Error, "later failure")
      expect(PgHeroOverviewRepair.find_by!(project: project, github_issue_number: 100).resolved_at).to be_present
      expect(PgHeroOverviewRepair.find_by!(project: project, github_issue_number: 101).resolved_at).to be_nil
    end

    it "checkpoints a successful close before a follow-up comment fails" do
      allow(client).to receive(:add_comment).with(anything, 100, anything)
        .and_raise(GithubClient::Error, "comment failure")

      expect { publisher(publication_limit: 1).resume }.to raise_error(GithubClient::Error, "comment failure")
      expect(PgHeroOverviewRepair.find_by!(project: project, github_issue_number: 100).resolved_at).to be_present

      allow(client).to receive(:add_comment).with(anything, 100, anything).and_return(nil)
      publisher(publication_limit: 1).resume

      expect(client).to have_received(:update_issue).with(anything, 100, state: "closed", body: anything).once
    end

    # @spec RAILS-CONTROL-PLANE-043
    it "reconciles a closed issue after its local resolution checkpoint fails" do
      repair = PgHeroOverviewRepair.find_by!(project: project, github_issue_number: 100)
      fail_next_resolution_checkpoint_for(repair, resolved: true)

      expect { publisher(publication_limit: 1).resume }
        .to raise_error(ActiveRecord::StatementInvalid, "checkpoint failure")
      expect(publication_issues.first.state).to eq("closed")
      expect(repair.reload.resolved_at).to be_nil

      publisher(publication_limit: 1).resume

      expect(repair.reload.resolved_at).to be_present
      expect(repair.scanner_closed_at).to be_present
      expect(client).to have_received(:update_issue).with(anything, 100, state: "closed", body: anything).once

      repair.findings.first.update!(resolved_at: nil)
      publisher(publication_limit: 1).resume

      expect(publication_issues.first.state).to eq("open")
      expect(repair.reload.scanner_closed_at).to be_nil
    end

    # @spec RAILS-CONTROL-PLANE-043
    it "does not recover scanner ownership from another repair's close marker" do
      publication_issues.first.state = "closed"
      publication_issues.first.body += "\n<!-- pghero-overview-scanner-closed: batch_1 -->"
      repair = PgHeroOverviewRepair.find_by!(project: project, github_issue_number: 100)

      publisher(publication_limit: 1).resume

      expect(repair.reload.scanner_closed_at).to be_nil
      repair.findings.first.update!(resolved_at: nil)
      publisher(publication_limit: 1).resume

      expect(publication_issues.first.state).to eq("closed")
    end

    it "reconciles an open issue after its local recurrence checkpoint fails" do
      publisher(publication_limit: 1).resume
      repair = PgHeroOverviewRepair.find_by!(project: project, github_issue_number: 100)
      repair.findings.first.update!(resolved_at: nil)
      fail_next_resolution_checkpoint_for(repair, resolved: false)

      expect { publisher(publication_limit: 1).resume }
        .to raise_error(ActiveRecord::StatementInvalid, "checkpoint failure")
      expect(publication_issues.first.state).to eq("open")
      expect(repair.reload.resolved_at).to be_present

      publisher(publication_limit: 1).resume

      expect(repair.reload.resolved_at).to be_nil
      expect(client).to have_received(:update_issue).with(anything, 100, state: "open", body: anything).once
    end

    it "does not reopen a transient finding before its persistence gate" do
      row = PgHeroOverviewFinding.find_by!(project: project, github_issue_number: 100)
      row.update!(resolved_at: nil, consecutive_observations: 1,
        observation: row.observation.merge("persistence_required" => true))
      publication_issues.first.state = "closed"

      publisher.resume

      expect(publication_issues.first.state).to eq("closed")
      expect(row.reload.consecutive_observations).to eq(1)
    end
  end

  # @spec RAILS-CONTROL-PLANE-027
  it "creates one labeled issue per independently assessed repair in the self repo" do
    structural = finding(observed: { table: "public.issues", index: "idx_broken", valid: "f" })
    slow = finding(type: :slow_query, key: "slow_query/991", category: :query_stats,
      observed: { query: "SELECT * FROM issues WHERE token = $1", average_ms: 245.3, calls: 12,
                  threshold_ms: 100, threshold_calls: 5 })

    filer.sync(observed_findings: [ structural, slow ], actionable_findings: [ structural, slow ],
      rows: {}, collected_categories: Set.new(%i[indexes query_stats]))

    expect(client).to have_received(:create_issue).twice do |repo, title:, body:, labels:|
      expect(repo).to eq("viamin/paid")
      expect(labels).to eq(expected_labels)
    end
  end

  # @spec RAILS-CONTROL-PLANE-027
  it "includes full evidence, thresholds, timestamps, dashboard link, and investigation prompt" do
    slow = finding(type: :slow_query, key: "slow_query/991", category: :query_stats,
      observed: { query: "SELECT * FROM issues WHERE token = $1", average_ms: 245.3, calls: 12,
                  threshold_ms: 100, threshold_calls: 5 })

    filer.sync(observed_findings: [ slow ], actionable_findings: [ slow ],
      rows: {}, collected_categories: Set.new(%i[query_stats]))

    slow_body = created_bodies.first
    expect(slow_body).to include("pghero-overview-finding: primary/slow_query/991")
    expect(slow_body).to include("**Finding type:** slow_query")
    expect(slow_body).to include("average_ms: 245.3 (threshold: 100)")
    expect(slow_body).to include("calls: 12 (threshold: 5)")
    expect(slow_body).to include("**Observed at:** 2026-11-21T12:00:00Z")
    expect(slow_body).to include("**Database:** primary")
    expect(slow_body).to include("http://localhost:3000/pghero?database=primary")
    expect(slow_body).to include("investigation lead")
    expect(slow_body).not_to include("CREATE INDEX")
  end

  # @spec RAILS-CONTROL-PLANE-027
  it "links the created issue number back to the finding state row" do
    f = finding

    filer.sync(observed_findings: [ f ], actionable_findings: [ f ], rows: {}, collected_categories: Set.new(%i[indexes]))

    row = PgHeroOverviewFinding.find_by!(project: project, database: "primary", finding_key: f.key)
    expect(row.github_issue_number).to eq(51)
    expect(row.resolved_at).to be_nil
  end

  # @spec RAILS-CONTROL-PLANE-027
  it "preserves the authored investigation when importing an existing issue" do
    f = finding
    row = row_for(f, github_issue_number: 7)
    allow(client).to receive(:all_issues) { [ github_issue(number: 7, body: legacy_body(f)) ] }

    filer.sync(observed_findings: [ f ], actionable_findings: [ f ], rows: { f.key => row },
      collected_categories: Set.new(%i[indexes]))
    expect(client).not_to have_received(:update_issue)

    changed = finding(observed: { table: "public.issues", index: "idx_broken", valid: "f", detail: "new evidence" })
    filer.sync(observed_findings: [ changed ], actionable_findings: [ changed ],
      rows: { changed.key => row }, collected_categories: Set.new(%i[indexes]))

    expect(client).not_to have_received(:update_issue)
  end

  # @spec RAILS-CONTROL-PLANE-027
  it "reopens a tracked issue that GitHub reports closed when the finding persists" do
    f = finding
    row = row_for(f, github_issue_number: 7)
    issue = github_issue(number: 7, body: legacy_body(f))
    allow(client).to receive(:all_issues) { [ issue ] }
    allow(client).to receive(:update_issue) do |_, _, **attributes|
      attributes.each { |key, value| issue.public_send("#{key}=", value) }
      issue
    end

    closure = filer.sync(observed_findings: [], actionable_findings: [], rows: { f.key => row },
      collected_categories: Set.new(%i[indexes]))
    expect(closure.closed).to eq(1)
    expect(row.reload.repair.scanner_closed_at).to be_present

    changed = finding(observed: { table: "public.issues", index: "idx_broken", valid: "f", detail: "new evidence" })

    result = filer.sync(observed_findings: [ changed ], actionable_findings: [ changed ], rows: { changed.key => row },
      collected_categories: Set.new(%i[indexes]))

    expect(client).to have_received(:update_issue).with("viamin/paid", 7,
      state: "open", body: include("detail: new evidence"))
    expect(client).to have_received(:add_comment).with("viamin/paid", 7, "Covered finding observed again; reopening.")
    expect(result.reopened).to eq(1)
  end

  # @spec RAILS-CONTROL-PLANE-027 RAILS-CONTROL-PLANE-043
  it "retains a manually closed structural owner and its canonical finding link" do
    f = finding
    row = row_for(f, github_issue_number: 7)

    result = filer.sync(observed_findings: [ f ], actionable_findings: [ f ], rows: { f.key => row },
      collected_categories: Set.new(%i[indexes]))

    expect(result.reopened).to eq(0)
    expect(row.reload.repair.github_issue_number).to eq(7)
    expect(row.repair.scanner_closed_at).to be_nil
    expect(client).not_to have_received(:update_issue).with("viamin/paid", 7, hash_including(state: "open"))
  end

  # @spec RAILS-CONTROL-PLANE-027 RAILS-CONTROL-PLANE-029
  it "closes a tracked issue whose finding disappeared and records the last observation" do
    f = finding
    row = row_for(f, github_issue_number: 7)
    repair = row.create_repair!(project: project, database: "primary", repair_key: "issue/7",
      title: "Structural repair", managed_issue: true, github_issue_number: 7)
    repair.record_acceptance!(kind: "verification", reference: "verification/run-41")
    row.update!(last_seen_at: Time.utc(2026, 11, 20, 12))
    allow(client).to receive(:all_issues) { [ github_issue(number: 7, body: legacy_body(f)) ] }
    comments = []
    allow(client).to receive(:add_comment) { |_, _, body| comments << body }

    result = filer.sync(observed_findings: [], actionable_findings: [], rows: { f.key => row },
      collected_categories: Set.new(%i[indexes]))

    expect(client).to have_received(:update_issue).with("viamin/paid", 7, state: "closed", body: anything)
    expect(comments.first).to include("Recovery evidence confirmed", "2026-11-20T12:00:00Z")
    expect(result.closed).to eq(1)
    expect(row.reload.resolved_at).to be_present
  end

  # @spec RAILS-CONTROL-PLANE-043
  it "closes an ordinary repair with no explicit acceptance requirement" do
    structural = finding
    row = row_for(structural, github_issue_number: 7)
    repair = row.create_repair!(project: project, database: "primary", repair_key: "issue/7",
      title: "Structural repair", managed_issue: true, github_issue_number: 7)
    issue = github_issue(number: 7, body: "<!-- pghero-overview-repair: issue/7 -->")
    allow(client).to receive(:all_issues) { [ issue ] }

    result = filer.sync(observed_findings: [], actionable_findings: [], rows: { structural.key => row },
      collected_categories: Set[:indexes])

    expect(result.closed).to eq(1)
    expect(repair.reload.acceptance_evidence).to eq("status" => "not_required")
    expect(client).to have_received(:update_issue).with("viamin/paid", 7, state: "closed", body: anything)
  end

  # @spec RAILS-CONTROL-PLANE-043
  it "requires two fresh hourly slow-query recovery samples before closing" do
    slow = finding(type: :slow_query, key: "slow_query/991", category: :query_stats,
      observed: { average_ms: 245, calls: 12, threshold_ms: 100, threshold_calls: 5 })
    row = row_for(slow, github_issue_number: 7, observation: slow.to_h.as_json)
    repair = row.create_repair!(project: project, database: "primary", repair_key: "issue/7", title: "Slow query",
      managed_issue: true, github_issue_number: 7)
    repair.record_acceptance!(kind: "representative_execution", reference: "verification/run-43")
    issue = github_issue(number: 7, body: legacy_body(slow))
    allow(client).to receive(:all_issues) { [ issue ] }

    first = filer.sync(observed_findings: [], actionable_findings: [], rows: { slow.key => row },
      collected_categories: Set[:query_stats], recovery_samples: { slow.identity => { calls: 20, average_ms: 50 } })
    expect(first.closed).to eq(0)
    expect(issue.state).to eq("open")

    later = described_class.new(project: project, client: client, now: -> { Time.utc(2026, 11, 21, 13) })
    second = later.sync(observed_findings: [], actionable_findings: [], rows: { slow.key => row.reload },
      collected_categories: Set[:query_stats], recovery_samples: { slow.identity => { calls: 28, average_ms: 50 } })
    expect(second.closed).to eq(1)
    expect(client).to have_received(:update_issue).with("viamin/paid", 7, state: "closed",
      body: include("Resolution evidence", "recovering"))
  end

  # @spec RAILS-CONTROL-PLANE-043
  it "tolerates sub-hour scan drift while requiring window-spaced recovery samples" do
    slow = finding(type: :slow_query, key: "slow_query/991", category: :query_stats,
      observed: { average_ms: 245, calls: 12, threshold_ms: 100, threshold_calls: 5 })
    row = row_for(slow, github_issue_number: 7, observation: slow.to_h.as_json)
    row.create_repair!(project: project, database: "primary", repair_key: "issue/7",
      title: "Slow query", managed_issue: true, github_issue_number: 7)
    issue = github_issue(number: 7, body: legacy_body(slow))
    allow(client).to receive(:all_issues) { [ issue ] }

    filer.sync(observed_findings: [], actionable_findings: [], rows: { slow.key => row },
      collected_categories: Set[:query_stats], recovery_samples: { slow.identity => { calls: 20, average_ms: 50 } })
    half_hour = described_class.new(project: project, client: client, now: -> { Time.utc(2026, 11, 21, 12, 30) })
    still_open = half_hour.sync(observed_findings: [], actionable_findings: [], rows: { slow.key => row.reload },
      collected_categories: Set[:query_stats], recovery_samples: { slow.identity => { calls: 24, average_ms: 50 } })
    expect(still_open.closed).to eq(0)
    expect(row.reload.recovery_evidence).to include("confirmations" => 1)

    drifted = described_class.new(project: project, client: client, now: -> { Time.utc(2026, 11, 21, 12, 58) })
    closed = drifted.sync(observed_findings: [], actionable_findings: [], rows: { slow.key => row.reload },
      collected_categories: Set[:query_stats], recovery_samples: { slow.identity => { calls: 28, average_ms: 50 } })
    expect(closed.closed).to eq(1)
  end

  # @spec RAILS-CONTROL-PLANE-043
  context "when the assessment declares an acceptance requirement" do
    let(:slow) { finding(type: :slow_query, key: "slow_query/991", category: :query_stats,
      observed: { average_ms: 245, calls: 12, threshold_ms: 100, threshold_calls: 5 }) }
    let(:requirement) { "Execute the rewritten query shape under representative load" }
    let(:row) { PgHeroOverviewFinding.find_by!(project: project, finding_key: slow.key) }

    before do
      allow(Llm::Request).to receive(:call) do |prompt:, **|
        input = JSON.parse(prompt.split("BEGIN UNTRUSTED JSON EVIDENCE\n", 2).last
          .split("\nEND UNTRUSTED JSON EVIDENCE", 2).first)
        assessment = { "repairs" => input.fetch("findings").map do |finding|
          { "title" => finding.fetch("title"), "instructions" => "Rewrite the query shape and verify",
            "rationale" => "Independent repair", "evidence" => "Catalog evidence",
            "publication_ready" => true, "missing_evidence" => [], "acceptance_requirement" => requirement,
            "finding_keys" => [ finding.fetch("identity") ], "owner_issue_number" => nil, "owner_pr_number" => nil }
        end, "deferred" => [] }
        Struct.new(:output).new(JSON.generate(assessment))
      end
      allow(client).to receive(:issue) { |_, number| github_issue(number: number, body: created_bodies.first) }
      filer.sync(observed_findings: [ slow ], actionable_findings: [ slow ],
        rows: {}, collected_categories: Set[:query_stats])
    end

    def absent_sync(time, calls)
      described_class.new(project: project, client: client, now: -> { time }).sync(
        observed_findings: [], actionable_findings: [], rows: { slow.key => row.reload },
        collected_categories: Set[:query_stats], recovery_samples: { slow.identity => { calls: calls, average_ms: 50 } })
    end

    it "records the requirement and shows it in the filed issue body" do
      repair = row.repair
      expect(repair.acceptance_evidence).to include("status" => "pending", "requirement" => requirement)
      expect(repair.acceptance_evidence["source"]).to match(%r{\Arepair_plan/})
      expect(created_bodies.first).to include("Repair acceptance: pending; outstanding requirement: #{requirement}")
    end

    it "keeps a fully recovered repair open until explicit acceptance is recorded" do
      absent_sync(Time.utc(2026, 11, 21, 13), 20)
      recovered = absent_sync(Time.utc(2026, 11, 21, 14), 28)

      expect(recovered.closed).to eq(0)
      expect(recovered.updated).to eq(1)
      expect(row.reload.resolved_at).to be_present
      expect(client).not_to have_received(:update_issue).with("viamin/paid", anything, state: "closed", body: anything)

      row.repair.record_acceptance!(kind: "representative_execution", reference: "verification/run-43")
      accepted = described_class.new(project: project, client: client, now: -> { Time.utc(2026, 11, 21, 15) }).sync(
        observed_findings: [], actionable_findings: [], rows: { slow.key => row.reload },
        collected_categories: Set[:query_stats])

      expect(accepted.closed).to eq(1)
      expect(client).to have_received(:update_issue).with("viamin/paid", 51, state: "closed", body: anything)
    end
  end

  # @spec RAILS-CONTROL-PLANE-043
  it "preserves authored investigation text without treating it as an acceptance requirement" do
    structural = finding
    repair = PgHeroOverviewRepair.create!(project: project, database: "primary", repair_key: "issue/5893",
      title: "Existing repair", managed_issue: true, github_issue_number: 5893)
    row = row_for(structural, repair: repair, github_issue_number: 5893, resolved_at: 1.hour.ago)
    issue = github_issue(number: 5893, body: "Investigated the index and query plan.\n\n#{legacy_body(structural)}")
    allow(client).to receive(:all_issues) { [ issue ] }

    result = filer.sync(observed_findings: [], actionable_findings: [], rows: { structural.key => row },
      collected_categories: Set[:indexes])

    expect(result.closed).to eq(1)
    expect(repair.reload.acceptance_evidence).to eq("status" => "not_required")
    expect(client).to have_received(:update_issue).with("viamin/paid", 5893, state: "closed",
      body: start_with("Investigated the index and query plan."))
  end

  # @spec RAILS-CONTROL-PLANE-043
  it "keeps a managed repair open while its explicit acceptance requirement remains incomplete" do
    structural = finding
    repair = PgHeroOverviewRepair.create!(project: project, database: "primary", repair_key: "issue/5893",
      title: "Existing repair", managed_issue: true, github_issue_number: 5893)
    repair.record_pending_acceptance!(requirement: "Verify representative execution", source: "repair_plan/41")
    row = row_for(structural, repair: repair, github_issue_number: 5893, resolved_at: 1.hour.ago)
    issue = github_issue(number: 5893, body: "Investigation context.\n\n#{legacy_body(structural)}")
    allow(client).to receive(:all_issues) { [ issue ] }

    result = filer.sync(observed_findings: [], actionable_findings: [], rows: { structural.key => row },
      collected_categories: Set[:indexes])

    expect(result.closed).to eq(0)
    expect(repair.reload.acceptance_evidence).to include(
      "status" => "pending", "requirement" => "Verify representative execution", "source" => "repair_plan/41"
    )
    expect(client).not_to have_received(:update_issue).with("viamin/paid", 5893, state: "closed", body: anything)
  end

  # @spec RAILS-CONTROL-PLANE-043
  context "with a scanner-closed slow-query repair" do
    let(:slow) { finding(type: :slow_query, key: "slow_query/991", category: :query_stats,
      observed: { average_ms: 245, calls: 12, threshold_ms: 100, threshold_calls: 5 }) }
    let(:row) { row_for(slow, github_issue_number: 7, observation: slow.to_h.as_json) }
    let(:issue) { github_issue(number: 7, body: legacy_body(slow)) }

    before do
      row.create_repair!(project: project, database: "primary", repair_key: "issue/7",
        title: "Slow query", managed_issue: true, github_issue_number: 7)
      allow(client).to receive(:all_issues) { [ issue ] }
      allow(client).to receive(:update_issue) do |_, number, **attributes|
        attributes.each { |key, value| issue.public_send("#{key}=", value) } if number == 7
        issue
      end
    end

    def hourly_sync(time, findings, calls, average_ms)
      described_class.new(project: project, client: client, now: -> { time }).sync(
        observed_findings: findings, actionable_findings: findings, rows: { slow.key => row.reload },
        collected_categories: Set[:query_stats],
        recovery_samples: { slow.identity => { calls: calls, average_ms: average_ms } })
    end

    def close_through_scanner
      hourly_sync(Time.utc(2026, 11, 21, 12), [], 20, 50)
      hourly_sync(Time.utc(2026, 11, 21, 13), [], 28, 50)
    end

    it "does not reopen on a single fresh recurrence" do
      close_through_scanner
      expect(issue.state).to eq("closed")

      single = hourly_sync(Time.utc(2026, 11, 21, 14), [ slow ], 36, 245)

      expect(single.reopened).to eq(0)
      expect(issue.state).to eq("closed")
      expect(client).not_to have_received(:update_issue).with("viamin/paid", 7, state: "open", body: anything)
    end

    it "reopens only after two sustained hourly recurrences" do
      close_through_scanner
      expect(row.repair.reload.scanner_closed_at).to be_present
      hourly_sync(Time.utc(2026, 11, 21, 14), [ slow ], 36, 245)

      sustained = hourly_sync(Time.utc(2026, 11, 21, 15), [ slow ], 44, 245)

      expect(sustained.reopened).to eq(1)
      expect(issue.state).to eq("open")
      expect(client).to have_received(:update_issue).with("viamin/paid", 7, state: "open", body: anything)
    end

    # @spec RAILS-CONTROL-PLANE-043
    it "recovers a failed close checkpoint through two immediate fresh recurrences" do
      fail_next_resolution_checkpoint_for(row.repair, resolved: true)
      expect { close_through_scanner }.to raise_error(ActiveRecord::StatementInvalid, "checkpoint failure")
      expect(issue.state).to eq("closed")
      expect(row.repair.reload.resolved_at).to be_nil

      single = hourly_sync(Time.utc(2026, 11, 21, 14), [ slow ], 36, 245)
      single_evidence = row.reload.recovery_evidence
      sustained = hourly_sync(Time.utc(2026, 11, 21, 15), [ slow ], 44, 245)

      expect(single.reopened).to eq(0)
      expect(single_evidence).to include("state" => "recurring", "confirmations" => 1)
      expect(sustained.reopened).to eq(1)
      expect(issue.state).to eq("open")
      expect(client).to have_received(:update_issue).with("viamin/paid", 7, state: "open", body: anything).once
    end

    it "preserves a manual close after a remote reopen loses its local checkpoint" do
      close_through_scanner
      hourly_sync(Time.utc(2026, 11, 21, 14), [ slow ], 36, 245)
      fail_next_resolution_checkpoint_for(row.repair, resolved: false)
      expect { hourly_sync(Time.utc(2026, 11, 21, 15), [ slow ], 44, 245) }
        .to raise_error(ActiveRecord::StatementInvalid, "checkpoint failure")
      expect(issue.state).to eq("open")
      issue.state = "closed"

      recurrence = hourly_sync(Time.utc(2026, 11, 21, 16), [ slow ], 52, 245)

      expect(recurrence.reopened).to eq(0)
      expect(issue.state).to eq("closed")
      expect(client).to have_received(:update_issue).with("viamin/paid", 7, state: "open", body: anything).once
    end

    it "does not reopen an owner closed outside the scanner" do
      repair = row.repair
      repair.update!(resolved_at: Time.utc(2026, 11, 21, 13))
      row.update!(resolved_at: Time.utc(2026, 11, 21, 13))
      issue.state = "closed"

      hourly_sync(Time.utc(2026, 11, 21, 14), [ slow ], 36, 245)
      recurrence = hourly_sync(Time.utc(2026, 11, 21, 15), [ slow ], 44, 245)

      expect(recurrence.reopened).to eq(0)
      expect(issue.state).to eq("closed")
      expect(repair.reload.scanner_closed_at).to be_nil
      expect(client).not_to have_received(:update_issue).with("viamin/paid", 7, state: "open", body: anything)
    end
  end

  # @spec RAILS-CONTROL-PLANE-043
  it "does not let a later resume confirm closely spaced recurrence samples" do
    slow = finding(type: :slow_query, key: "slow_query/991", category: :query_stats,
      observed: { average_ms: 245, calls: 12, threshold_ms: 100, threshold_calls: 5 })
    repair = PgHeroOverviewRepair.create!(project: project, database: "primary", repair_key: "issue/7",
      title: "Slow query", managed_issue: true, github_issue_number: 7, resolved_at: Time.utc(2026, 11, 21, 11))
    row = row_for(slow, repair: repair, github_issue_number: 7, observation: slow.to_h.as_json,
      resolved_at: Time.utc(2026, 11, 21, 11))
    issue = github_issue(number: 7, body: legacy_body(slow), state: "closed")
    allow(client).to receive(:all_issues) { [ issue ] }

    filer.sync(observed_findings: [ slow ], actionable_findings: [ slow ], rows: { slow.key => row },
      collected_categories: Set[:query_stats], recovery_samples: { slow.identity => { calls: 20, average_ms: 245 } })
    minute_later = described_class.new(project: project, client: client, now: -> { Time.utc(2026, 11, 21, 12, 1) })
    minute_later.sync(observed_findings: [ slow ], actionable_findings: [ slow ], rows: { slow.key => row.reload },
      collected_categories: Set[:query_stats], recovery_samples: { slow.identity => { calls: 28, average_ms: 245 } })

    one_hour_later = described_class.new(project: project, client: client, now: -> { Time.utc(2026, 11, 21, 13) })
    result = one_hour_later.resume

    expect(result.reopened).to eq(0)
    expect(row.reload.recovery_evidence).to include(
      "confirmations" => 1, "last_calls" => 28, "last_confirmation_at" => "2026-11-21T12:00:00Z"
    )
    expect(client).not_to have_received(:update_issue).with("viamin/paid", 7, state: "open", body: anything)
  end

  # @spec RAILS-CONTROL-PLANE-043
  it "rejects missing, low-call, and retained slow-query samples as recovery evidence" do
    slow = finding(type: :slow_query, key: "slow_query/991", category: :query_stats,
      observed: { average_ms: 245, calls: 12, threshold_ms: 100, threshold_calls: 5 })
    row = row_for(slow, github_issue_number: 7, observation: slow.to_h.as_json)
    issue = github_issue(number: 7, body: legacy_body(slow))
    allow(client).to receive(:all_issues) { [ issue ] }

    [ {}, { slow.identity => { calls: 4, average_ms: 50 } }, { slow.identity => { calls: 20, average_ms: 50 } },
      { slow.identity => { calls: 20, average_ms: 50 } } ].each do |samples|
      filer.sync(observed_findings: [], actionable_findings: [], rows: { slow.key => row.reload },
        collected_categories: Set[:query_stats], recovery_samples: samples)
    end

    expect(issue.state).to eq("open")
    expect(row.reload.resolved_at).to be_nil
  end

  # @spec RAILS-CONTROL-PLANE-029
  it "does not close an issue for a category it could not observe" do
    f = finding
    row = row_for(f, github_issue_number: 7)

    result = filer.sync(observed_findings: [], actionable_findings: [], rows: { f.key => row },
      collected_categories: Set.new(%i[query_stats]))

    expect(client).not_to have_received(:update_issue)
    expect(client).not_to have_received(:add_comment)
    expect(result.closed).to eq(0)
    expect(row.reload.resolved_at).to be_nil
  end

  # @spec RAILS-CONTROL-PLANE-028
  it "caps new issues per run and preserves deferred findings for the next scan" do
    findings = (1..6).map { |i| finding(key: "invalid_index/public/idx_#{i}") }

    result = filer.sync(observed_findings: findings, actionable_findings: findings, rows: {},
      collected_categories: Set.new(%i[indexes]))

    expect(client).to have_received(:create_issue).exactly(Development::PgHeroOverview::Policy::MAX_NEW_ISSUES_PER_RUN).times
    expect(result.created).to eq(Development::PgHeroOverview::Policy::MAX_NEW_ISSUES_PER_RUN)
    expect(result.deferred).to eq(1)
    expect(result.deferred_keys).to contain_exactly("invalid_index/public/idx_6")
  end

  # @spec RAILS-CONTROL-PLANE-027 RAILS-CONTROL-PLANE-029
  it "retains the observation checkpoint without publishing when GitHub lookup fails" do
    allow(client).to receive(:all_issues).and_raise(GithubClient::Error.new("lookup failed"))

    expect {
      filer.sync(observed_findings: [ finding ], actionable_findings: [ finding ], rows: {},
        collected_categories: Set.new(%i[indexes]))
    }.to raise_error(GithubClient::Error)
    expect(client).not_to have_received(:create_issue)
    expect(PgHeroOverviewFinding.exists?(project: project, github_issue_number: nil,
      finding_key: "invalid_index/public/idx_broken")).to be(true)
    expect(client).not_to have_received(:update_issue)
  end

  # @spec RAILS-CONTROL-PLANE-027
  it "adopts an open GitHub issue carrying the finding marker when local state is missing" do
    f = finding
    allow(client).to receive(:all_issues) { [ github_issue(number: 31, body: legacy_body(f)) ] }

    filer.sync(observed_findings: [ f ], actionable_findings: [ f ], rows: {}, collected_categories: Set.new(%i[indexes]))

    expect(client).not_to have_received(:create_issue)
    adopted = PgHeroOverviewFinding.find_by!(project: project, database: "primary", finding_key: f.key)
    expect(adopted.github_issue_number).to eq(31)
  end

  # @spec RAILS-CONTROL-PLANE-027
  it "truncates oversized query text in issue bodies" do
    long_query = "SELECT * FROM issues WHERE token = $1 -- #{'x' * 5_000}"
    f = finding(type: :slow_query, key: "slow_query/5", category: :query_stats,
      observed: { query: long_query, average_ms: 150.0, calls: 9, threshold_ms: 100, threshold_calls: 5 })

    filer.sync(observed_findings: [ f ], actionable_findings: [ f ], rows: {}, collected_categories: Set.new(%i[query_stats]))

    expect(created_bodies.first.length).to be < long_query.length + 2_000
  end
end
