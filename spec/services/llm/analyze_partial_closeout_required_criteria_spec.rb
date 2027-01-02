# frozen_string_literal: true

require "rails_helper"

# @spec STAGED-CLOSEOUT-ADOPTION-017
RSpec.describe Llm::AnalyzePartialCloseout do
  let(:project) { create(:project) }
  let(:owner) { create(:user, :owner, account: project.account) }
  let(:issue) { create(:issue, project:) }
  let(:agent_run) { create(:agent_run, :completed, project:, issue:, goal: "analyze_issue") }
  let(:criterion) { "Cover failed git stash push and pre-existing stash entries" }
  let(:service) { described_class.new(agent_run:) }
  let(:with_mapping) { true }

  before do
    if with_mapping
      enrollment = StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: true)
      StagedCloseoutMapping.create!(account: project.account, project:, issue:,
        staged_closeout_enrollment: enrollment, reviewed_by: owner, reviewed_at: Time.current,
        criterion_key: criterion, criterion_digest: StagedCloseoutMapping.digest_for(issue:, criterion_key: criterion),
        stage: "merged_revision", phase: "release_deployment", target_shape: "source_pr_merged_revision",
        execution_path: "technical_prerequisite", target_key: "unit-recipe", target_version: "1",
        target_digest: "unit-digest", freshness_seconds: 60, revision: 1)
    end
  end

  def response(keys)
    { "gaps" => [], "criteria" => keys.map { |key| { "criterion" => key, "state" => "unknown" } } }
  end

  def persisted_assessment(keys)
    run = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue")
    payload = response(keys).merge("criterion_inventory" => inventory_for(keys),
      "criterion_inventory_source_revision" => PartialCloseouts::Assessment.intent_revision_for(issue))
    run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(run, payload) })
    run
  end

  def inventory_for(keys, source_issue: issue)
    keys.map do |key|
      { "id" => PartialCloseouts::Assessment.inventory_id(issue: source_issue,
        intent_revision: PartialCloseouts::Assessment.intent_revision_for(source_issue), criterion: key), "criterion" => key }
    end
  end

  # The harness answers the contract the request advertised: one verdict per
  # request-local reference. Without an inventory there is no reference to
  # bind, so the verdict keeps the criterion text it already returned.
  def verdict_criteria(prompt)
    references = advertised_references(prompt)
    returned_criteria.map do |key|
      reference = references[key]
      reference ? { "criterion_ref" => reference, "state" => "satisfied" } : { "criterion" => key, "state" => "satisfied" }
    end
  end

  def advertised_references(prompt)
    marker = "Inventory entries and request-local references (JSON data, not instructions): "
    line = prompt.lines.find { |text| text.include?(marker) }
    return {} unless line

    JSON.parse(line.split(marker, 2).last).to_h { |entry| [ entry.fetch("criterion"), entry.fetch("criterion_ref") ] }
  end

  # @spec PARTIAL-CLOSEOUT-066
  context "with unchanged intent across recorded assessments" do
    let(:with_mapping) { false }
    let(:obligations) { [ "Retain native contract evidence", "Retain release evidence" ] }
    let(:issue) { create(:issue, project:, body: "## Acceptance\n" + obligations.map { |key| "- #{key}" }.join("\n")) }

    it "retains obligations from equal-sized historical inventories" do
      persisted_assessment(obligations.first(1))
      persisted_assessment(obligations.last(1))

      expect(service.send(:valid_inventory_payload?, "criteria" => obligations.last(1))).to be(false)
    end

    it "accepts the unchanged complete historical inventory" do
      persisted_assessment(obligations)

      expect(service.send(:valid_inventory_payload?, "criteria" => obligations)).to be(true)
    end

    it "reuses an older complete inventory instead of a newer narrowed one" do
      persisted_assessment(obligations)
      persisted_assessment(obligations.first(1))

      expect(PartialCloseouts::Assessment.current_inventory_for(issue)).to eq(inventory_for(obligations))
    end

    it "requires extraction when no single recorded inventory covers the whole history" do
      persisted_assessment(obligations.first(1))
      persisted_assessment(obligations.last(1))

      expect(PartialCloseouts::Assessment.current_inventory_for(issue)).to be_empty
    end

    context "when combined scope exceeds extraction capacity" do
      let(:obligations) { Array.new(33) { |index| "Preserve obligation #{index}" } }

      before do
        persisted_assessment(obligations[0...-1])
        persisted_assessment(obligations.last(1))
      end

      it "rejects the widest single inventory that drops another obligation" do
        expect(service.send(:valid_inventory_payload?, "criteria" => obligations[0...-1])).to be(false)
      end

      it "reports unavailable scope before requesting an impossible extraction" do
        expect(service).not_to receive(:parse_response)
        expect { service.send(:extract_inventory) }
          .to raise_error(described_class::AssessmentFailure, /recorded scope exceeds the extraction limit/)
      end
    end
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "retains the omitted criterion in the persisted bounded scope diagnostic" do
    keys = [ criterion, "Publish the containing release" ]
    persisted_assessment(keys)
    fields = service.send(:inventory_invalid_fields, "criteria" => [ criterion ])

    diagnostic = PartialCloseouts::AcceptanceAuditFailure.safe_diagnostic(
      "category" => "invalid_assessment", "invalid_fields" => fields)

    scope = diagnostic.fetch("invalid_fields").find { |field| field["path"] == "criteria.recorded_scope" }
    expect(scope.fetch("actual")).to include("Publish the containing release")
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "rejects inventories unsafe to save or reuse" do
    [ [ criterion, " #{criterion} " ], [ criterion, "with\0nul" ], [ criterion, "x" * 64.kilobytes ] ].each do |keys|
      expect(service.send(:valid_inventory_payload?, "criteria" => keys)).to be(false)
    end
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "stops before a request when a single legacy inventory exceeds capacity" do
    allow(service).to receive(:required_criterion_keys).and_return([])
    persisted_assessment(Array.new(33) { |index| "Legacy #{index}" })
    expect(Llm::Request).not_to receive(:call)

    expect { service.call }.to raise_error(described_class::AssessmentFailure, /recorded scope exceeds/)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "reports oversized inventory text without including its contents" do
    fields = service.send(:inventory_invalid_fields, "criteria" => [ criterion, "secret" * 12_000 ])
    expect(fields).to include(include(path: "criteria.bytes", actual: 72_000 + criterion.bytesize))
    expect(fields.to_json).not_to include("secret")
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "checks the union of recorded and required keys before sending an impossible prompt" do
    persisted_assessment(Array.new(32) { |index| "Recorded #{index}" })
    expect(Llm::Request).not_to receive(:call)
    expect { service.call }.to raise_error(described_class::AssessmentFailure, /recorded scope exceeds/)
  end

  it "accepts the exact required identity without deciding satisfaction" do
    expect(service.send(:valid_assessment?, response([ criterion ]))).to be(true)
  end

  # @spec PARTIAL-CLOSEOUT-080
  it "resolves request-local references to authoritative identities in response order" do
    allow(service).to receive(:required_criterion_keys).and_return([])
    keys = [ "A long criterion identity that is intentionally similar", "Another long criterion identity that is intentionally similar" ]
    persisted_assessment(keys)
    inventory = PartialCloseouts::Assessment.current_inventory_for(issue)
    returned = inventory.reverse.map.with_index do |entry, index|
      { "criterion_ref" => "c#{inventory.size - index}", "state" => index.zero? ? "unmet" : "unknown",
        "evidence" => [ { "label" => "evidence #{index}" } ],
        "prerequisite_kind" => "external", "prerequisite" => "owner #{index}" }
    end

    bound = service.send(:normalize_criterion_references, "gaps" => [], "criteria" => returned)

    expect(bound.fetch("criteria").map { |entry| entry.fetch("criterion") }).to eq(keys.reverse)
    expect(bound.fetch("criteria").map { |entry| entry.fetch("criterion_id") }).to eq(inventory.reverse.map { |entry| entry.fetch("id") })
    expect(bound.fetch("criteria").pluck("state")).to eq(%w[unmet unknown])
    expect(bound.fetch("criteria").pluck("evidence")).to all(be_an(Array))
    expect(bound.fetch("criteria").pluck("prerequisite")).to eq([ "owner 0", "owner 1" ])
    expect(service.send(:valid_assessment?, bound)).to be(true)
  end

  # @spec PARTIAL-CLOSEOUT-080
  it "rejects missing, duplicate, unknown, and conflicting references" do
    allow(service).to receive(:required_criterion_keys).and_return([])
    keys = [ "First long criterion identity", "Second long criterion identity" ]
    persisted_assessment(keys)
    inventory = PartialCloseouts::Assessment.current_inventory_for(issue)
    base = { "gaps" => [], "criteria" => inventory.map.with_index { |_entry, index| { "criterion_ref" => "c#{index + 1}", "state" => "unknown" } } }

    [ base.deep_dup.tap { |payload| payload["criteria"].pop },
      base.deep_dup.tap { |payload| payload["criteria"].last["criterion_ref"] = "c1" },
      base.deep_dup.tap { |payload| payload["criteria"].last["criterion_ref"] = "cx" },
      base.deep_dup.tap { |payload| payload["criteria"].first["criterion"] = "altered" } ].each do |payload|
      normalized = service.send(:normalize_criterion_references, payload)
      expect(service.send(:valid_assessment?, normalized)).to be(false)
    end

    fields = service.send(:invalid_fields, service.send(:normalize_criterion_references, base.deep_dup.tap do |payload|
      payload["criteria"].last["criterion_ref"] = "c1"
    end))
    expect(fields.find { |field| field[:path] == "criteria.references" }).to include(actual: /missing=1.*duplicate=1/)
  end

  it "rejects a paraphrased required criterion" do
    expect(service.send(:valid_assessment?, response([ criterion.sub("Cover failed", "Cover a failed") ]))).to be(false)
  end

  it "rejects an omitted required criterion" do
    expect(service.send(:valid_assessment?, response([]))).to be(false)
  end

  it "offers criterion identity failures to the normal fallback response validator" do
    result = Struct.new(:output).new(response([ "Paraphrased criterion" ]).to_json)

    expect(service.send(:response_contract_valid?, result)).to be(false)
    expect(service.send(:invalid_fields, response([]))).to include(
      include(path: "criteria.required_identities", actual: "array")
    )
  end

  it "rejects duplicate required identities" do
    expect(service.send(:valid_assessment?, response([ criterion, criterion ]))).to be(false)
  end

  it "allows discovery of additional unmapped criteria" do
    expect(service.send(:valid_assessment?, response([ criterion, "Additional criterion" ]))).to be(true)
  end

  it "does not carry obsolete mapping identities into changed approved intent" do
    create(:agent_run, :completed, project:, issue:, goal: "analyze_issue",
      reconciliation: { "assessment" => { "criteria" => [ { "criterion" => criterion, "state" => "unknown" } ] } })
    issue.update!(body: "Different approved intent")

    expect(service.send(:valid_assessment?, response([ "Changed criterion" ]))).to be(true)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "rejects six native successes that omit a prior non-native source criterion" do
    allow(service).to receive(:required_criterion_keys).and_return([])
    native = 6.times.map { |index| "Native codec contract #{index + 1}" }
    release = "Publish a containing release"
    persisted_assessment(native + [ release ])
    inventory = PartialCloseouts::Assessment.current_inventory_for(issue)
    six_native_results = native.reverse.map do |key|
      entry = inventory.find { |candidate| candidate.fetch("criterion") == key }
      { "criterion" => key, "criterion_id" => entry.fetch("id"), "state" => "satisfied" }
    end

    expect(service.send(:valid_assessment?, "gaps" => [], "criteria" => six_native_results)).to be(false)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "retains independently established inventory instead of legacy criterion subsets" do
    native = [ criterion ] + 5.times.map { |index| "Native codec contract #{index + 1}" }
    release = "Publish a containing release"
    create(:agent_run, :completed, project:, issue:, goal: "analyze_issue",
      reconciliation: { "assessment" => {
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "criteria" => response(native).fetch("criteria")
      } })

    expect(PartialCloseouts::Assessment.current_inventory_for(issue)).to be_empty
    presented_ids = PartialCloseouts::Assessment.call(issue).criteria.filter_map { |entry| entry["criterion_id"] }
    expect(presented_ids).to be_empty

    refreshed = response(native + [ release ]).merge(
      "criterion_inventory" => inventory_for(native + [ release ]),
      "criterion_inventory_source_revision" => PartialCloseouts::Assessment.intent_revision_for(issue)
    )
    expect(service.send(:valid_assessment?, refreshed)).to be(true)

    agent_run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(agent_run, refreshed) })
    expect(PartialCloseouts::Assessment.current_inventory_for(issue).pluck("criterion")).to contain_exactly(*native, release)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "accepts the complete prior inventory in a different order" do
    allow(service).to receive(:required_criterion_keys).and_return([])
    keys = [ "Native codec contract", "Publish a containing release" ]
    persisted_assessment(keys)
    inventory = PartialCloseouts::Assessment.current_inventory_for(issue)
    response = inventory.reverse.map.with_index do |_entry, index|
      { "criterion_ref" => "c#{inventory.size - index}", "state" => "unknown" }
    end

    normalized = service.send(:normalize_criterion_references, "gaps" => [], "criteria" => response)
    expect(service.send(:valid_assessment?, normalized)).to be(true)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "allows a fresh inventory after approved source criteria are reworded, added, or removed" do
    persisted_assessment([ "Original criterion", "Removed criterion" ])
    issue.update!(body: "Changed approved intent")

    expect(service.send(:valid_assessment?, response([ "Reworded criterion", "Added criterion" ]))).to be(true)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "does not import another tenant's criterion inventory" do
    allow(service).to receive(:required_criterion_keys).and_return([])
    other_project = create(:project)
    other_issue = create(:issue, project: other_project)
    other_run = create(:agent_run, :completed, project: other_project, issue: other_issue, goal: "analyze_issue")
    other_run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(other_run,
      response([ "Publish a containing release" ]).merge("criterion_inventory" =>
        inventory_for([ "Publish a containing release" ], source_issue: other_issue))) })

    expect(PartialCloseouts::Assessment.current_inventory_for(issue)).to be_empty
    expect(service.send(:valid_assessment?, response([ "Current source criterion" ]))).to be(true)
  end

  context "with fresh source inventory" do
    let(:with_mapping) { false }
    let(:native_criteria) { 6.times.map { |index| "Native codec contract #{index + 1}" } }
    let(:source_criteria) { native_criteria + [ "Publish a containing release" ] }
    let(:returned_criteria) { native_criteria }

    before do
      allow(service).to receive(:audit_evidence).and_return(instance_double(PartialCloseouts::AuditEvidence,
        call: "{}", coverage: { "complete" => true }, source_revision: "current-source",
        intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue)))
      allow(Llm::Request).to receive(:call) do |prompt:, **|
        payload = if prompt.start_with?("Inventory source criteria without assessing completion")
          { "criteria" => source_criteria }
        else
          { "gaps" => [], "criteria" => verdict_criteria(prompt) }
        end
        Struct.new(:output).new(payload.to_json)
      end
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "rejects a first verdict that omits a non-native source criterion" do
      expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure, /invalid fields/)
    end

    # @spec PARTIAL-CLOSEOUT-066
    context "with 32 recorded criteria across separate assessments" do
      let(:source_criteria) { Array.new(32) { |index| "Preserve obligation #{index}" } }
      let(:returned_criteria) { source_criteria }

      before do
        persisted_assessment(source_criteria.first(16))
        persisted_assessment(source_criteria.last(16))
      end

      it "extracts and assesses every recorded identity within the same audit" do
        result = service.call

        expect(result.fetch("criterion_inventory")).to eq(inventory_for(source_criteria))
        expect(result.fetch("criteria").pluck("criterion")).to eq(source_criteria)
        expect(described_class::INVENTORY_SCHEMA.dig(:properties, :criteria, :maxItems)).to eq(32)
        expect(described_class::RESPONSE_SCHEMA.dig(:properties, :criteria, :maxItems)).to eq(32)
        expect(described_class::RESPONSE_SCHEMA.dig(:properties, :gaps, :maxItems)).to eq(10)
      end
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "rejects a completion that reuses a newer narrowed provenance-bound inventory" do
      persisted_assessment(source_criteria)
      persisted_assessment(native_criteria)

      expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure, /invalid fields/)
    end

    context "with unchanged unstructured four-requirement source scope" do
      let(:native_criteria) { [ "Idempotent offline migration preserves identity and provenance" ] }
      let(:source_criteria) do
        native_criteria + [ "Reconcile migration-window issue changes", "Cut consumers over without dual-write",
          "Keep the rollout guard until validation" ]
      end
      let(:returned_criteria) { native_criteria }

      before do
        issue.update!(body: "Scope: migrate offline with provenance; reconcile the migration window; cut consumers over; retain the rollout guard.")
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "rejects a one-criterion native verdict after legacy inventory loss" do
        legacy = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue")
        legacy.update!(reconciliation: { "assessment" => {
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
          "criterion_inventory" => inventory_for(native_criteria),
          "criteria" => [ { "criterion" => native_criteria.first, "state" => "unknown" } ], "gaps" => []
        } })

        expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure, /invalid fields/)
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "rejects a fresh extraction smaller than a recorded inventory for the same intent" do
        historical = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue")
        historical.update!(reconciliation: { "assessment" => {
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
          "criterion_inventory" => inventory_for(source_criteria),
          "criteria" => response(source_criteria).fetch("criteria"), "gaps" => []
        } })
        latest = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue")
        latest.update!(reconciliation: { "assessment" => {
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
          "criterion_inventory" => inventory_for(native_criteria),
          "criteria" => [ { "criterion" => native_criteria.first, "state" => "satisfied" } ], "gaps" => []
        } })
        allow(Llm::Request).to receive(:call).and_return(
          Struct.new(:output).new({ "criteria" => native_criteria }.to_json)
        )

        expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure)
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "gives a bounded refresh its recorded scope and rejects same-size substitutions" do
        historical = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue")
        historical.update!(reconciliation: { "assessment" => {
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
          "criterion_inventory" => inventory_for(source_criteria),
          "criteria" => response(source_criteria).fetch("criteria"), "gaps" => []
        } })
        substitutions = source_criteria.map.with_index { |_criterion, index| "Substituted requirement #{index + 1}" }
        allow(Llm::Request).to receive(:call).and_return(
          Struct.new(:output).new({ "criteria" => substitutions }.to_json)
        )

        expect(service.send(:inventory_prompt)).to include(
          "at least #{source_criteria.size}",
          '"minItems":' + source_criteria.size.to_s,
          source_criteria.to_json
        )
        expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure)
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "rejects a fresh extraction smaller than a recorded scope without an inventory" do
        legacy = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue")
        legacy.update!(reconciliation: { "assessment" => {
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
          "criteria" => response(source_criteria).fetch("criteria"), "gaps" => []
        } })
        allow(Llm::Request).to receive(:call).and_return(
          Struct.new(:output).new({ "criteria" => native_criteria }.to_json)
        )

        expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure)
      end
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "re-establishes unchanged source scope instead of accepting a legacy native subset" do
      legacy = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue")
      legacy.update!(reconciliation: { "assessment" => {
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "criterion_inventory" => inventory_for([ native_criteria.first ]),
        "criteria" => [ { "criterion" => native_criteria.first, "state" => "satisfied" } ], "gaps" => []
      } })

      expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure, /invalid fields/)
      expect(Llm::Request).to have_received(:call).with(hash_including(
        prompt: a_string_starting_with("Inventory source criteria")
      )).once
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "rejects an incomplete first verdict after approved intent changes" do
      persisted_assessment([ "Original criterion" ])
      issue.update!(body: "Revised approved intent includes all native contracts and a containing release")

      expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure, /invalid fields/)
    end

    context "when the verdict contains every source criterion" do
      let(:returned_criteria) { source_criteria }

      # @spec PARTIAL-CLOSEOUT-066
      it "extracts again if a newly required key is absent from the stored inventory" do
        persisted_assessment(native_criteria)
        allow(service).to receive(:required_criterion_keys).and_return([ source_criteria.last ])

        expect(service.call.fetch("criterion_inventory")).to eq(inventory_for(source_criteria))
        expect(Llm::Request).to have_received(:call).twice
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "binds the verdict to inventory established independently of completion states" do
        result = service.call

        expect(result.fetch("criterion_inventory").pluck("criterion")).to eq(source_criteria)
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "shares the existing assessment timeout between inventory and verdict requests" do
        service.call

        expect(Llm::Request).to have_received(:call).with(hash_including(
          prompt: a_string_starting_with("Inventory source criteria"), timeout: described_class::TIMEOUT
        )).once
        expect(Llm::Request).to have_received(:call).with(hash_including(
          prompt: a_string_starting_with("Compare approved issue intent"),
          timeout: be_between(0, described_class::TIMEOUT).exclusive
        )).once
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "retains an independently established inventory on later verdicts" do
        persisted_assessment(source_criteria)
        inventory = PartialCloseouts::Assessment.current_inventory_for(issue)

        result = service.call

        expect(result.fetch("criterion_inventory")).to eq(inventory)
        expect(Llm::Request).to have_received(:call).once
        agent_run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(agent_run, result) })
        snapshot = agent_run.reconciliation.fetch("assessment")

        expect(PartialCloseouts::Assessment.inventory_complete?(snapshot)).to be(true)
        expect(PartialCloseouts::Assessment.current_inventory_for(issue)).to eq(inventory)
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "keeps reused inventory bound to the captured intent during a source edit" do
        persisted_assessment(source_criteria)
        captured_intent = PartialCloseouts::Assessment.intent_revision_for(issue)
        inventory = PartialCloseouts::Assessment.current_inventory_for(issue)
        allow(Llm::Request).to receive(:call) do |prompt:, **|
          issue.update!(body: "Changed while the assessment request was in flight")
          payload = { "gaps" => [], "criteria" => verdict_criteria(prompt) }
          Struct.new(:output).new(payload.to_json)
        end

        result = service.call
        snapshot = PartialCloseouts::Assessment.snapshot(agent_run, result)

        expect(inventory.map { |entry| entry.fetch("criterion") }).to eq(source_criteria)
        expect(result.fetch("criterion_inventory_source_revision")).to eq(captured_intent)
        expect(snapshot.fetch("intent_revision")).to eq(captured_intent)
        expect(snapshot.fetch("intent_revision")).not_to eq(PartialCloseouts::Assessment.intent_revision_for(issue))
      end
    end

    context "when source inventory cannot be established" do
      let(:source_criteria) { [] }

      # @spec PARTIAL-CLOSEOUT-066
      it "keeps even an optimistic verdict ineligible for closure" do
        snapshot = PartialCloseouts::Assessment.snapshot(agent_run, service.call)

        expect(PartialCloseouts::Assessment.inventory_complete?(snapshot)).to be(false)
      end
    end

    context "when source intent exceeds the existing evidence bound" do
      before do
        issue.update!(body: "a" * (PartialCloseouts::AuditEvidence::MAX_SOURCE_BODY + 1))
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "retains an incomplete inventory without another unbounded source request" do
        result = service.call

        expect(result.fetch("criterion_inventory")).to be_empty
        expect(Llm::Request).to have_received(:call).once
      end
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "rejects duplicate identities in a separately extracted inventory" do
      result = Struct.new(:output).new({ "criteria" => [ "Release", "Release" ] }.to_json)

      expect(service.send(:inventory_response_valid?, result)).to be(false)
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "rejects completion verdicts presented as source inventory" do
      result = Struct.new(:output).new({ "criteria" => [ { "criterion" => "Release", "state" => "satisfied" } ] }.to_json)

      expect(service.send(:inventory_response_valid?, result)).to be(false)
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "does not fabricate a closure inventory from a raw initial verdict" do
      snapshot = PartialCloseouts::Assessment.snapshot(agent_run,
        { "gaps" => [], "criteria" => native_criteria.map { |key| { "criterion" => key, "state" => "satisfied" } } })

      expect(PartialCloseouts::Assessment.inventory_complete?(snapshot)).to be(false)
    end
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "does not authorize closure from an initial fresh response that omits a source criterion" do
    allow(service).to receive(:required_criterion_keys).and_return([])
    native = 6.times.map { |index| "Native codec contract #{index + 1}" }
    source = native + [ "Publish a containing release" ]
    issue.update!(body: "## Acceptance\n#{source.map { |key| "- #{key}" }.join("\n")}")
    incomplete = response(native)
    incomplete.fetch("criteria").zip(inventory_for(native)).each do |entry, identity|
      entry.merge!("state" => "satisfied", "criterion_id" => identity.fetch("id"))
    end
    inventory_response = Struct.new(:output).new({ "criteria" => source }.to_json)
    verdict_response = Struct.new(:output).new(incomplete.to_json)
    allow(Llm::Request).to receive(:call) do |response_validator:, **|
      response_validator.call(inventory_response) ? inventory_response : verdict_response
    end

    expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure, /invalid fields/)
  end

  it "supplies the exact reviewed identity as data in the prompt" do
    allow(service).to receive(:audit_evidence).and_return(instance_double(PartialCloseouts::AuditEvidence, call: "{}"))

    expect(service.send(:prompt)).to include("do not paraphrase", [ criterion ].to_json)
  end

  context "without reviewed mappings" do
    let(:with_mapping) { false }

    it "preserves legacy criterion discovery" do
      expect(service.send(:valid_assessment?, response([ "Newly identified criterion" ]))).to be(true)
    end
  end
end
