# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "development_pghero rake tasks" do # rubocop:disable RSpec/DescribeClass
  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("development:pg_hero_repair_acceptance")
  end

  describe "development:pg_hero_overview_scan" do
    # @spec RAILS-CONTROL-PLANE-026
    it "uses the same scheduled job path as the recurring scan" do
      allow(PgHeroOverviewScanJob).to receive(:perform_now).and_return(nil)

      Rake.application.invoke_task("development:pg_hero_overview_scan")

      expect(PgHeroOverviewScanJob).to have_received(:perform_now)
    end

    it "is defined with a description documenting the manual verification path" do
      rake_source = Rails.root.join("lib/tasks/development_pghero.rake").read

      expect(rake_source).to include("desc \"Scan the development PgHero Overview")
      expect(rake_source).to include("PgHeroOverviewScanJob.perform_now")
    end

    # @spec RAILS-CONTROL-PLANE-035
    it "previews through the scheduled job with writes disabled" do
      allow(PgHeroOverviewScanJob).to receive(:perform_now).with(dry_run: true).and_return([])

      expect { Rake.application.invoke_task("development:pg_hero_overview_preview") }.to output("[]\n").to_stdout
      expect(PgHeroOverviewScanJob).to have_received(:perform_now).with(dry_run: true)
    end
  end

  describe "development:pg_hero_repair_acceptance" do
    let(:project) { create(:project) }
    let(:task) { Rake::Task["development:pg_hero_repair_acceptance"] }

    before { task.reenable }

    # The surrounding environment may export PROJECT_ID for unrelated tooling;
    # only an operator's deliberate value may scope acceptance recording.
    around do |example|
      previous = ENV["PROJECT_ID"]
      ENV.delete("PROJECT_ID")
      begin
        example.run
      ensure
        ENV["PROJECT_ID"] = previous if previous
      end
    end

    def repair_for(target_project, number: 7)
      PgHeroOverviewRepair.create!(project: target_project, database: "primary", repair_key: "issue/#{number}",
        title: "Slow query", managed_issue: true, github_issue_number: number)
    end

    # @spec RAILS-CONTROL-PLANE-043
    it "records acceptance evidence on the repair owning the issue" do
      repair = repair_for(project)

      expect { task.invoke(7, "representative_execution", "verification/run-7") }
        .to output(/Recorded representative_execution acceptance/).to_stdout

      expect(repair.reload.acceptance_evidence).to include("status" => "satisfied",
        "kind" => "representative_execution", "reference" => "verification/run-7")
    end

    # @spec RAILS-CONTROL-PLANE-043
    it "reports unowned issue numbers without recording evidence" do
      expect { task.invoke(999, "representative_execution", "verification/run-9") }
        .to raise_error(SystemExit).and output(/No development PgHero repair owns issue #999/).to_stderr
    end

    # @spec RAILS-CONTROL-PLANE-043
    it "requires PROJECT_ID when several self repos own the same issue number" do
      repair_for(project)
      repair_for(create(:project))

      expect { task.invoke(7, "representative_execution", "verification/run-7") }
        .to raise_error(SystemExit).and output(/several self repos/).to_stderr

      ENV["PROJECT_ID"] = project.id.to_s
      task.reenable
      expect { task.invoke(7, "representative_execution", "verification/run-7") }
        .to output(/Recorded representative_execution acceptance/).to_stdout
      expect(PgHeroOverviewRepair.find_by!(project: project, github_issue_number: 7).acceptance_evidence)
        .to include("status" => "satisfied")
    end

    it "is defined with a description documenting the manual acceptance path" do
      rake_source = Rails.root.join("lib/tasks/development_pghero.rake").read

      expect(rake_source).to include('desc "Record explicit acceptance evidence for a development PgHero repair issue')
      expect(rake_source).to include("record_acceptance!")
    end
  end
end
