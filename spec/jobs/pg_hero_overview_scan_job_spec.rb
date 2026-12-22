# frozen_string_literal: true

require "rails_helper"

RSpec.describe PgHeroOverviewScanJob do
  # @spec RAILS-CONTROL-PLANE-025
  it "does not invoke the scanner outside development" do
    expect(Development::PgHeroOverview::Scan).not_to receive(:new)

    expect { described_class.perform_now }.not_to raise_error
  end

  it "runs on the maintenance queue" do
    expect(described_class.queue_name).to eq("within_1_hour")
  end

  # @spec RAILS-CONTROL-PLANE-026
  it "prevents concurrent and overlapping scans" do
    config = described_class.good_job_concurrency_config

    expect(config[:perform_limit]).to eq(1)
    expect(config[:enqueue_limit]).to eq(1)
    expect(config[:key]).to eq("pghero_overview_scan")
  end

  # @spec RAILS-CONTROL-PLANE-029
  it "retries collection when setup fails before a project scan starts" do
    account = create(:account)
    allow(Rails).to receive(:env).and_return("development".inquiry)
    create(:project, account: account, owner: "viamin", repo: "paid")
    create(:tenant_setting, account: account, self_repo_full_name: "viamin/paid")
    allow(Development::PgHeroOverview::Scan).to receive(:new).and_raise(GithubClient::Error.new("lookup failed"))

    described_class.perform_now

    expect(enqueued_jobs_count_for(described_class)).to eq(1)
    retry_job = ActiveJob::Base.queue_adapter.enqueued_jobs.find { |job| job[:job] == described_class }
    arguments = ActiveJob::Arguments.deserialize(retry_job.fetch(:args)).first
    expect(arguments).to include(publication_only: false, project_progress: {})
  end

  # @spec RAILS-CONTROL-PLANE-042
  it "retains the four-attempt GitHub retry limit with publication-only arguments" do
    account = create(:account)
    allow(Rails).to receive(:env).and_return("development".inquiry)
    create(:project, account: account, owner: "viamin", repo: "paid")
    create(:tenant_setting, account: account, self_repo_full_name: "viamin/paid")
    scan = instance_double(Development::PgHeroOverview::Scan)
    allow(scan).to receive(:call).and_raise(GithubClient::Error, "lookup failed")
    allow(Development::PgHeroOverview::Scan).to receive(:new).and_return(scan)

    expect do
      perform_enqueued_jobs(only: described_class) { described_class.perform_later }
    end.to raise_error(Minitest::UnexpectedError) do |error|
      expect(error.error).to be_a(GithubClient::Error)
    end

    expect(scan).to have_received(:call).exactly(4).times
    expect(scan).to have_received(:call).with(publication_only: true).exactly(3).times
  end

  # @spec RAILS-CONTROL-PLANE-026
  context "with a configured self repo in development" do
    let(:account) { create(:account) }

    before do
      allow(Rails).to receive(:env).and_return("development".inquiry)
      create(:project, account: account, owner: "viamin", repo: "paid")
      create(:tenant_setting, account: account, self_repo_full_name: "viamin/paid")
    end

    it "scans through the shared service path with the self-repo project" do
      scan = instance_double(Development::PgHeroOverview::Scan, call:
        Development::PgHeroOverview::Scan::Result.new(
          skipped: false, created: 0, updated: 0, reopened: 0, closed: 0, deferred: 0,
          deferred_keys: [], incomplete_categories: [], findings: 0))
      allow(Development::PgHeroOverview::Scan).to receive(:new).and_return(scan)

      described_class.perform_now

      expect(Development::PgHeroOverview::Scan).to have_received(:new) do |project:, **|
        expect(project.full_name).to eq("viamin/paid")
      end
      expect(scan).to have_received(:call)
    end

    # @spec RAILS-CONTROL-PLANE-042
    it "schedules publication-only continuation for a bounded batch" do
      result = Development::PgHeroOverview::Scan::Result.new(skipped: false, created: 0,
        updated: 0, reopened: 0, closed: 25, deferred: 0, deferred_keys: [],
        incomplete_categories: [], findings: 0, pending_repairs: 10)
      scan = instance_double(Development::PgHeroOverview::Scan, call: result)
      allow(Development::PgHeroOverview::Scan).to receive(:new).and_return(scan)

      described_class.perform_now

      expect(ActiveJob::Base.queue_adapter.enqueued_jobs).to include(
        include(job: described_class, args: [ include("continuation_attempt" => 1,
          "project_progress" => include(Project.last.id.to_s => "publication")) ]))
    end

    # @spec RAILS-CONTROL-PLANE-042
    it "surfaces continuation exhaustion instead of retrying forever" do
      result = Development::PgHeroOverview::Scan::Result.new(skipped: false, created: 0,
        updated: 0, reopened: 0, closed: 0, deferred: 0, deferred_keys: [],
        incomplete_categories: [], findings: 0, pending_repairs: 1)
      scan = instance_double(Development::PgHeroOverview::Scan, call: result)
      allow(Development::PgHeroOverview::Scan).to receive(:new).and_return(scan)

      expect { described_class.perform_now(publication_only: true, continuation_attempt: 10) }
        .to raise_error(PgHeroOverviewScanJob::PublicationIncomplete)
      expect(scan).to have_received(:call).with(publication_only: true)
      expect(enqueued_jobs_count_for(described_class)).to eq(0)
    end

    # @spec RAILS-CONTROL-PLANE-042
    it "resumes publication after a hard timeout while retaining the failed outcome" do
      scan = instance_double(Development::PgHeroOverview::Scan)
      allow(scan).to receive(:call).and_raise(ApplicationJob::PerformTimeoutError, "budget expired")
      allow(Development::PgHeroOverview::Scan).to receive(:new).and_return(scan)

      expect { described_class.perform_now }.to raise_error(ApplicationJob::PerformTimeoutError)
      expect(ActiveJob::Base.queue_adapter.enqueued_jobs).to include(
        include(job: described_class, args: [ include("continuation_attempt" => 1,
          "project_progress" => include(Project.last.id.to_s => "publication")) ]))
    end

    # @spec RAILS-CONTROL-PLANE-042
    it "does not schedule publication from a dry run" do
      result = Development::PgHeroOverview::Scan::Result.new(skipped: false, created: 0,
        updated: 0, reopened: 0, closed: 0, deferred: 0, deferred_keys: [],
        incomplete_categories: [], findings: 0, pending_repairs: 1)
      allow(Development::PgHeroOverview::Scan).to receive(:new).and_return(
        instance_double(Development::PgHeroOverview::Scan, call: result))

      described_class.perform_now(dry_run: true)

      expect(enqueued_jobs_count_for(described_class)).to eq(0)
    end

    # @spec RAILS-CONTROL-PLANE-042
    it "recognizes a job timeout wrapped by an HTTP client" do
      scan = instance_double(Development::PgHeroOverview::Scan)
      allow(scan).to receive(:call) do
        begin
          raise ApplicationJob::PerformTimeoutError, "budget expired"
        rescue ApplicationJob::PerformTimeoutError
          raise IOError, "HTTP interrupted"
        end
      end
      allow(Development::PgHeroOverview::Scan).to receive(:new).and_return(scan)

      expect { described_class.perform_now }.to raise_error(IOError)
      expect(enqueued_jobs_count_for(described_class)).to eq(1)
    end
  end

  context "with several accounts" do
    let(:projects) do
      3.times.map do |index|
        account = create(:account)
        create(:tenant_setting, account: account, self_repo_full_name: "viamin/repo#{index}")
        create(:project, account: account, owner: "viamin", repo: "repo#{index}")
      end
    end
    let(:result) do
      Development::PgHeroOverview::Scan::Result.new(skipped: false, created: 0,
        updated: 0, reopened: 0, closed: 0, deferred: 0, deferred_keys: [],
        incomplete_categories: [], findings: 0)
    end
    let(:scans) { projects.map { instance_double(Development::PgHeroOverview::Scan, call: result) } }

    before do
      allow(Rails).to receive(:env).and_return("development".inquiry)
      scans
      allow(Development::PgHeroOverview::Scan).to receive(:new) do |project:, **|
        scans.fetch(projects.index { |candidate| candidate.id == project.id })
      end
    end

    [ GithubClient::Error, ApplicationJob::PerformTimeoutError ].each do |error_class|
      # @spec RAILS-CONTROL-PLANE-042
      it "retains each account's collection progress after #{error_class}" do
        attempts = 0
        allow(scans[1]).to receive(:call) do |**options|
          attempts += 1
          raise error_class, "publication failed" if attempts == 1

          expect(options).to eq(publication_only: true)
          result
        end

        if error_class == ApplicationJob::PerformTimeoutError
          expect { described_class.perform_now }.to raise_error(error_class)
        else
          described_class.perform_now
        end
        perform_enqueued_jobs(only: described_class)

        expect(scans[0]).to have_received(:call).with(no_args).once
        expect(scans[1]).to have_received(:call).twice
        expect(scans[2]).to have_received(:call).with(no_args).once
      end
    end
  end

  private

  def enqueued_jobs_count_for(job_class)
    ActiveJob::Base.queue_adapter.enqueued_jobs.count { |job| job[:job] == job_class }
  end
end
