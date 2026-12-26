# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Activities::ScanPaidPrsActivity, :no_db do
  subject(:activity) { described_class.new }

  let(:client) { instance_double(GithubClient) }
  let(:project) do
    Data.define(:full_name, :owner, :repo, :id) do
      def trusted_github_user?(login) = login == "viamin"
    end.new(
      full_name: "acme/widgets",
      owner: "acme",
      repo: "widgets",
      id: 1
    )
  end
  let(:issue) do
    Data.define(:body, :github_number).new(
      body: bounded_dependency_fixture(body),
      github_number: 42
    )
  end
  let(:body) { "Depends on #41" }
  let(:comments) { [] }

  before do
    allow(client).to receive(:issue_comments)
      .with(project.full_name, issue.github_number)
      .and_return(comments)
  end

  describe "#dependencies_resolved?" do
    it "returns false when a same-repo dependency PR is unmerged" do
      allow(client).to receive(:pull_request)
        .with(project.full_name, 41)
        .and_return(OpenStruct.new(number: 41, merged: false, merged_at: nil))

      expect(activity.send(:dependencies_resolved?, client, project, issue)).to be(false)
    end

    it "returns true when a removed dependency no longer applies" do
      allow(client).to receive(:issue_comments)
        .with(project.full_name, issue.github_number)
        .and_return([
          OpenStruct.new(
            body: bounded_dependency_fixture("No longer depends on #41"),
            user: OpenStruct.new(login: "viamin")
          )
        ])

      expect(client).not_to receive(:pull_request).with(project.full_name, 41)

      expect(activity.send(:dependencies_resolved?, client, project, issue)).to be(true)
    end

    it "returns false for cross-repo dependencies" do
      cross_repo_issue = Data.define(:body, :github_number).new(
        body: bounded_dependency_fixture("Depends on other/repo#41"),
        github_number: 42
      )

      expect(activity.send(:dependencies_resolved?, client, project, cross_repo_issue)).to be(false)
    end

    it "treats same-repo fully-qualified dependencies as local merge checks" do
      same_repo_issue = Data.define(:body, :github_number).new(
        body: bounded_dependency_fixture("Depends on acme/widgets#41"),
        github_number: 42
      )

      allow(client).to receive(:pull_request)
        .with(project.full_name, 41)
        .and_return(OpenStruct.new(number: 41, merged: true, merged_at: Time.current))

      expect(activity.send(:dependencies_resolved?, client, project, same_repo_issue)).to be(true)
    end

    it "returns true when all same-repo dependency PRs are merged" do
      allow(client).to receive(:pull_request)
        .with(project.full_name, 41)
        .and_return(OpenStruct.new(number: 41, merged: true, merged_at: Time.current))

      expect(activity.send(:dependencies_resolved?, client, project, issue)).to be(true)
    end

    it "accepts hash-shaped GitHub payloads for comments and PRs" do
      allow(client).to receive(:issue_comments)
        .with(project.full_name, issue.github_number)
        .and_return([
          {
            "body" => bounded_dependency_fixture("Depends on #41"),
            "user" => { "login" => "viamin" }
          }
        ])
      allow(client).to receive(:pull_request)
        .with(project.full_name, 41)
        .and_return({ "number" => 41, "merged" => true, "merged_at" => Time.current.iso8601 })

      hash_body_issue = Data.define(:body, :github_number).new(
        body: nil,
        github_number: 42
      )

      expect(activity.send(:dependencies_resolved?, client, project, hash_body_issue)).to be(true)
    end

    it "ignores nil comment collections and body-less comment payloads" do
      allow(client).to receive(:issue_comments)
        .with(project.full_name, issue.github_number)
        .and_return([ nil, OpenStruct.new(body: nil) ])
      allow(client).to receive(:pull_request)
        .with(project.full_name, 41)
        .and_return(OpenStruct.new(number: 41, merged: true, merged_at: Time.current))

      expect(activity.send(:dependencies_resolved?, client, project, issue)).to be(true)
    end

    context "when a dependency ref points to an issue rather than a PR" do
      before do
        # GitHub's pull_request endpoint 404s when N is an issue.
        allow(client).to receive(:pull_request)
          .with(project.full_name, 41)
          .and_raise(GithubClient::NotFoundError.new("Not Found"))
      end

      it "returns true when the issue is closed (upstream work is done)" do
        allow(client).to receive(:issue)
          .with(project.full_name, 41)
          .and_return(OpenStruct.new(number: 41, state: "closed"))

        expect(activity.send(:dependencies_resolved?, client, project, issue)).to be(true)
      end

      it "returns false when the issue is open" do
        allow(client).to receive(:issue)
          .with(project.full_name, 41)
          .and_return(OpenStruct.new(number: 41, state: "open"))

        expect(activity.send(:dependencies_resolved?, client, project, issue)).to be(false)
      end

      it "returns false when the ref does not exist as either PR or issue" do
        allow(client).to receive(:issue)
          .with(project.full_name, 41)
          .and_raise(GithubClient::NotFoundError.new("Not Found"))

        expect(activity.send(:dependencies_resolved?, client, project, issue)).to be(false)
      end

      it "accepts hash-shaped issue payloads" do
        allow(client).to receive(:issue)
          .with(project.full_name, 41)
          .and_return({ "number" => 41, "state" => "closed" })

        expect(activity.send(:dependencies_resolved?, client, project, issue)).to be(true)
      end
    end
  end

  describe "#human_dependency_check_required?" do
    it "returns false when any earlier human auto-merge gate already failed" do
      expect(activity.send(
        :human_dependency_check_required?,
        owner_approved: false,
        checks_green: true,
        mergeable: true,
        review_feedback_clear: true,
        blocking_reviews_complete: true
      )).to be(false)
    end

    it "returns true when the other human gates are satisfied" do
      expect(activity.send(
        :human_dependency_check_required?,
        owner_approved: true,
        checks_green: true,
        mergeable: true,
        review_feedback_clear: true,
        blocking_reviews_complete: true
      )).to be(true)
    end
  end

  describe "#bot_dependency_check_required?" do
    it "returns false when any earlier bot auto-merge gate already failed" do
      expect(activity.send(
        :bot_dependency_check_required?,
        dependabot_eligible: false,
        merge_executor_supported: true,
        checks_green: true,
        mergeable: true
      )).to be(false)
    end

    it "returns true only when the other bot gates are satisfied" do
      expect(activity.send(
        :bot_dependency_check_required?,
        dependabot_eligible: true,
        merge_executor_supported: true,
        checks_green: true,
        mergeable: true
      )).to be(true)
    end
  end
end
