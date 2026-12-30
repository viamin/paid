# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRuns::IngestExternal do
  describe ".call" do
    let(:project) do
      create(:project, interop_settings: {
        "adoption_mode" => "advisory",
        "external_execution_sources" => {
          "cursor" => true
        }
      })
    end

    # @spec MODEL-SELECTION-006
    it "stores the canonical ID of the requested model" do
      model = create(:llm_model)
      create(:llm_model_alias, alias_name: "latest", llm_model: model, effective_from: 1.day.ago)
      run = described_class.call(project:, attributes: {
        external_source_key: "cursor", external_run_key: "cursor-alias", requested_model: "latest"
      })
      expect(run).to have_attributes(requested_model: model.model_id, requested_model_source: "explicit")
    end

    it "creates an external agent run wired into the project metrics surface" do
      agent_run = nil

      expect {
        agent_run = described_class.call(
          project: project,
          attributes: {
            external_source_key: "cursor",
            external_run_key: "cursor-123",
            goal: "create_pr",
            status: "completed",
            custom_prompt: "Imported PR automation outcome"
          }
        )
      }.to have_enqueued_job(QualityMetricsCollectionJob)
        .and have_enqueued_job(HumanFeedbackCollectionJob)
        .and have_enqueued_job(AnomalyDetectionJob)

      expect(agent_run).to be_persisted
      expect(agent_run.execution_origin).to eq("external")
      expect(agent_run.external_source_key).to eq("cursor")
      expect(agent_run.adoption_mode_snapshot).to eq("advisory")
    end

    it "creates an external agent run without issue, prompt, or source pull request metadata" do
      agent_run = described_class.call(
        project: project,
        attributes: {
          external_source_key: "cursor",
          external_run_key: "cursor-blank-source"
        }
      )

      expect(agent_run).to be_persisted
      expect(agent_run.issue).to be_nil
      expect(agent_run.custom_prompt).to be_nil
      expect(agent_run.source_pull_request_number).to be_nil
    end

    it "backfills completed_at for finished external runs without an explicit completion timestamp" do
      freeze_time do
        agent_run = described_class.call(
          project: project,
          attributes: {
            external_source_key: "cursor",
            external_run_key: "cursor-finished-without-completed-at",
            status: "completed"
          }
        )

        expect(agent_run.completed_at).to eq(Time.current)
      end
    end

    it "rejects ingestion for sources that are not enabled on the project" do
      expect {
        described_class.call(
          project: project,
          attributes: {
            external_source_key: "devin",
            external_run_key: "devin-1",
            custom_prompt: "Imported run"
          }
        )
      }.to raise_error(ArgumentError, /not enabled/)
    end

    it "rejects ingestion when adoption mode does not permit it" do
      project.update!(interop_settings: {
        "adoption_mode" => "observe_only",
        "external_execution_sources" => { "cursor" => true }
      })

      expect {
        described_class.call(
          project: project,
          attributes: {
            external_source_key: "cursor",
            external_run_key: "cursor-123",
            custom_prompt: "Imported run"
          }
        )
      }.to raise_error(ArgumentError, /ingest_external_runs is not permitted/)
    end

    it "raises not found when the referenced issue belongs to another project" do
      other_issue = create(:issue)

      expect {
        described_class.call(
          project: project,
          attributes: {
            external_source_key: "cursor",
            external_run_key: "cursor-123",
            issue_id: other_issue.id
          }
        )
      }.to raise_error(ActiveRecord::RecordNotFound)
    end

    it "normalizes integration-specific external metadata before persisting" do
      agent_run = described_class.call(
        project: project,
        attributes: {
          external_source_key: "cursor",
          external_run_key: "cursor-metadata",
          external_metadata: {
            session_type: "composer",
            model: "gpt-5",
            metrics: {
              tokens_used: 321
            },
            ignored: "drop-me"
          }
        }
      )

      expect(agent_run.external_metadata).to eq({
        "session_type" => "composer",
        "model" => "gpt-5",
        "tokens_used" => 321
      })
    end
  end
end
