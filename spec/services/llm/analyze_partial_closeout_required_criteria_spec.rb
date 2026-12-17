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

  context "when legacy recorded scope exceeds the extraction limit" do
    let(:with_mapping) { false }

    # @spec PARTIAL-CLOSEOUT-066
    it "rejects a capped extraction rather than dropping recorded obligations" do
      keys = Array.new(PartialCloseouts::Reconcile::MAX_GAPS + 1) { |index| "Obligation #{index}" }
      create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "criteria" => response(keys).fetch("criteria")
      } })

      expect(service.send(:valid_inventory_payload?, "criteria" => keys[0...-1])).to be(false)
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "reports unavailable scope before requesting an impossible extraction" do
      keys = Array.new(PartialCloseouts::Reconcile::MAX_GAPS + 1) { |index| "Obligation #{index}" }
      create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "criteria" => response(keys).fetch("criteria")
      } })

      expect(service).not_to receive(:parse_response)
      expect { service.send(:extract_inventory) }
        .to raise_error(described_class::AssessmentFailure, /recorded scope exceeds the extraction limit/)
    end
  end

  it "accepts the exact required identity without deciding satisfaction" do
    expect(service.send(:valid_assessment?, response([ criterion ]))).to be(true)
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
    response = inventory.reverse.map do |entry|
      { "criterion" => entry.fetch("criterion"), "criterion_id" => entry.fetch("id"), "state" => "unknown" }
    end

    expect(service.send(:valid_assessment?, "gaps" => [], "criteria" => response)).to be(true)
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
          { "gaps" => [], "criteria" => returned_criteria.map do |key|
            { "criterion" => key, "criterion_id" => PartialCloseouts::Assessment.inventory_id(issue:,
              intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue), criterion: key), "state" => "satisfied" }
          end }
        end
        Struct.new(:output).new(payload.to_json)
      end
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "rejects a first verdict that omits a non-native source criterion" do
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

    context "with a recorded scope for the unchanged source intent" do
      before do
        historical = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue")
        historical.update!(reconciliation: { "assessment" => {
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
          "criterion_inventory" => inventory_for(source_criteria)
        } })
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "supplies the recorded scope and its floor to the assessor" do
        prompt = service.send(:inventory_prompt)

        expect(prompt).to include("at least #{source_criteria.size} distinct nonblank entries")
        expect(prompt).to include(%("minItems":#{source_criteria.size}))
        expect(prompt).to include(source_criteria.to_json)
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "rejects an extraction that substitutes a recorded criterion at the same size" do
        substituted = source_criteria[0..-2] + [ "Substituted criterion" ]
        allow(Llm::Request).to receive(:call).and_return(
          Struct.new(:output).new({ "criteria" => substituted }.to_json)
        )

        expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure) do |error|
          expect(error.diagnostic[:invalid_fields]).to include(
            include(path: "criteria.recorded_scope", expected: "#{source_criteria.size} recorded criteria retained")
          )
        end
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "accepts a refreshed inventory that retains the recorded criteria and adds one" do
        refreshed = source_criteria + [ "Publish an operator adoption notice" ]
        allow(Llm::Request).to receive(:call) do |prompt:, **|
          criteria = prompt.start_with?("Inventory source criteria") ? refreshed : nil
          payload = if criteria
            { "criteria" => criteria }
          else
            { "gaps" => [], "criteria" => refreshed.map do |key|
              { "criterion" => key, "criterion_id" => PartialCloseouts::Assessment.inventory_id(issue:,
                intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue), criterion: key), "state" => "satisfied" }
            end }
          end
          Struct.new(:output).new(payload.to_json)
        end

        result = service.call

        expect(result.fetch("criterion_inventory").pluck("criterion")).to eq(refreshed)
      end

      # @spec PARTIAL-CLOSEOUT-066
      it "names the recorded scope floor in the rejection diagnostics" do
        allow(Llm::Request).to receive(:call).and_return(
          Struct.new(:output).new({ "criteria" => [ source_criteria.first ] }.to_json)
        )

        expect { service.call }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure) do |error|
          expect(error.diagnostic[:invalid_fields]).to include(
            include(path: "criteria.size", expected: "at least #{source_criteria.size} criteria", actual: 1)
          )
        end
      end
    end

    # @spec PARTIAL-CLOSEOUT-066
    it "states no floor for a source intent without a recorded scope" do
      prompt = service.send(:inventory_prompt)

      expect(prompt).to include("at most #{described_class::MAX_GAPS} distinct nonblank entries")
      expect(prompt).not_to include("minItems")
    end

    context "when the verdict contains every source criterion" do
      let(:returned_criteria) { source_criteria }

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
        allow(Llm::Request).to receive(:call) do
          issue.update!(body: "Changed while the assessment request was in flight")
          payload = { "gaps" => [], "criteria" => inventory.map { |entry|
            { "criterion" => entry.fetch("criterion"), "criterion_id" => entry.fetch("id"), "state" => "satisfied" }
          } }
          Struct.new(:output).new(payload.to_json)
        end

        result = service.call
        snapshot = PartialCloseouts::Assessment.snapshot(agent_run, result)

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
        "gaps" => [], "criteria" => native_criteria.map { |key| { "criterion" => key, "state" => "satisfied" } })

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
