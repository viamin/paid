# frozen_string_literal: true

require "rails_helper"

RSpec.describe GithubClient do
  include_context "with recorded HTTP retry delays"
  let(:token) { "ghp_test_token_123456789012345678901234567890" }
  let(:health_endpoint) { GithubHealthState::DEFAULT_ENDPOINT }
  let(:client) { described_class.new(token: token, health_endpoint: health_endpoint) }
  let(:api_base) { "https://api.github.com" }

  describe "#pull_request_closing_issue_references" do
    let(:closing_issue_nodes) do
      [
        { number: 12, repository: { nameWithOwner: "owner/repo" } },
        { number: 34, repository: { nameWithOwner: "other/repo" } }
      ]
    end

    it "returns repository-qualified closing and manually linked issues" do
      stub_request(:post, "#{api_base}/graphql").to_return(
        status: 200,
        body: {
          data: {
            repository: {
              pullRequest: {
                closingIssuesReferences: {
                  nodes: closing_issue_nodes,
                  pageInfo: { hasNextPage: false }
                }
              }
            }
          }
        }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

      expect(client.pull_request_closing_issue_references("owner/repo", 42)).to eq([
        { repository: "owner/repo", number: 12 },
        { repository: "other/repo", number: 34 }
      ])
    end

    it "reads every page before returning closing issue evidence" do
      stub_request(:post, "#{api_base}/graphql")
        .with(body: hash_including("variables" => hash_including("after" => nil)))
        .to_return(status: 200, body: {
          data: { repository: { pullRequest: { closingIssuesReferences: {
            nodes: [ closing_issue_nodes.first ], pageInfo: { hasNextPage: true, endCursor: "next" }
          } } } }
        }.to_json, headers: { "Content-Type" => "application/json" })
      stub_request(:post, "#{api_base}/graphql")
        .with(body: hash_including("variables" => hash_including("after" => "next")))
        .to_return(status: 200, body: {
          data: { repository: { pullRequest: { closingIssuesReferences: {
            nodes: [ closing_issue_nodes.second ], pageInfo: { hasNextPage: false, endCursor: nil }
          } } } }
        }.to_json, headers: { "Content-Type" => "application/json" })

      expect(client.pull_request_closing_issue_references("owner/repo", 42)).to contain_exactly(
        { repository: "owner/repo", number: 12 },
        { repository: "other/repo", number: 34 }
      )
    end
  end

  describe "HTTP cache configuration" do
    let(:other_token) { "ghp_other_test_token_1234567890123456789012" }
    let(:other_client) { described_class.new(token: other_token, health_endpoint: health_endpoint) }

    it "uses JSON serialization for cached REST responses" do
      expect(client.send(:http_cache_options)[:serializer]).to eq(JSON)
    end

    it "scopes REST cache store by token digest" do
      store = client.send(:http_cache_options)[:store]
      other_store = other_client.send(:http_cache_options)[:store]

      expect(store).to be_a(GithubClient::TokenNamespacedStore)
      expect(other_store).to be_a(GithubClient::TokenNamespacedStore)

      underlying = ActiveSupport::Cache::MemoryStore.new
      token_a = Digest::SHA256.hexdigest(token)
      token_b = Digest::SHA256.hexdigest(other_token)
      scoped_a = GithubClient::TokenNamespacedStore.new(underlying, token_a)
      scoped_b = GithubClient::TokenNamespacedStore.new(underlying, token_b)

      scoped_a.write("test_key", "value_a")
      expect(scoped_a.read("test_key")).to eq("value_a")
      expect(scoped_b.read("test_key")).to be_nil
    end

    it "adds HTTP caching only to the REST connection" do
      rest_handlers = client.client.middleware.handlers.map(&:klass)
      graphql_handlers = client.send(:graphql_connection).builder.handlers.map(&:klass)

      expect(rest_handlers).to include(Faraday::HttpCache)
      expect(graphql_handlers).not_to include(Faraday::HttpCache)
    end
  end

  describe "#validate_token" do
    context "when token is valid" do
      before do
        stub_request(:get, "#{api_base}/user")
          .to_return(
            status: 200,
            body: {
              login: "testuser",
              id: 12345,
              name: "Test User",
              email: "test@example.com"
            }.to_json,
            headers: {
              "Content-Type" => "application/json",
              "X-OAuth-Scopes" => "repo, user"
            }
          )
      end

      it "returns user information" do
        result = client.validate_token

        expect(result[:login]).to eq("testuser")
        expect(result[:id]).to eq(12345)
        expect(result[:name]).to eq("Test User")
        expect(result[:email]).to eq("test@example.com")
      end

      it "returns nil expires_at for classic PATs without expiration header" do
        result = client.validate_token

        expect(result[:expires_at]).to be_nil
      end
    end

    context "when response includes expiration header" do
      before do
        stub_request(:get, "#{api_base}/user")
          .to_return(
            status: 200,
            body: {
              login: "testuser",
              id: 12345,
              name: "Test User",
              email: "test@example.com"
            }.to_json,
            headers: {
              "Content-Type" => "application/json",
              "X-OAuth-Scopes" => "",
              "github-authentication-token-expiration" => "2026-07-01 00:00:00 UTC"
            }
          )
      end

      it "returns parsed expires_at from response header" do
        result = client.validate_token

        expect(result[:expires_at]).to be_a(Time)
        expect(result[:expires_at]).to eq(Time.parse("2026-07-01 00:00:00 UTC"))
      end
    end

    context "when expiration header contains an invalid value" do
      before do
        stub_request(:get, "#{api_base}/user")
          .to_return(
            status: 200,
            body: {
              login: "testuser",
              id: 12345,
              name: "Test User",
              email: "test@example.com"
            }.to_json,
            headers: {
              "Content-Type" => "application/json",
              "X-OAuth-Scopes" => "",
              "github-authentication-token-expiration" => "not-a-date"
            }
          )
      end

      it "returns nil expires_at" do
        result = client.validate_token

        expect(result[:expires_at]).to be_nil
      end
    end

    context "when token is invalid" do
      before do
        stub_request(:get, "#{api_base}/user")
          .to_return(status: 401, body: { message: "Bad credentials" }.to_json)
      end

      it "raises AuthenticationError" do
        expect { client.validate_token }.to raise_error(GithubClient::AuthenticationError)
      end
    end
  end

  describe "#repository" do
    let(:repo) { "owner/repo" }

    context "when repository exists" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}")
          .to_return(
            status: 200,
            body: {
              id: 123,
              name: "repo",
              full_name: repo,
              private: false,
              description: "A test repository"
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns repository data" do
        result = client.repository(repo)

        expect(result.full_name).to eq(repo)
        expect(result.name).to eq("repo")
        expect(result.description).to eq("A test repository")
      end
    end

    context "when repository does not exist" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}")
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect { client.repository(repo) }.to raise_error(GithubClient::NotFoundError)
      end
    end

    context "when access is denied" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}")
          .to_return(status: 401, body: { message: "Bad credentials" }.to_json)
      end

      it "raises AuthenticationError" do
        expect { client.repository(repo) }.to raise_error(GithubClient::AuthenticationError)
      end
    end
  end

  describe "delegated pass-throughs" do
    # @spec GITHUB-SYNC-011
    let(:octokit_client) { instance_double(Octokit::Client) }
    let(:delegated_client) { described_class.new(token: token, health_endpoint: health_endpoint) }

    before do
      allow(Octokit::Client).to receive(:new).and_return(octokit_client)
      allow(octokit_client).to receive(:middleware=)
    end

    it "routes positional pass-through methods through the error-handling delegator" do
      repository = double(full_name: "owner/repo")
      allow(octokit_client).to receive(:repository).with("owner/repo").and_return(repository)

      expect(delegated_client).to respond_to(:repository)
      expect(delegated_client.repository("owner/repo")).to eq(repository)
    end

    it "routes keyword pass-through methods through the error-handling delegator" do
      response = instance_double(Sawyer::Resource)
      allow(octokit_client).to receive(:request_pull_request_review)
        .with("owner/repo", 42, reviewers: %w[alice bob])
        .and_return(response)

      expect(delegated_client.request_pull_request_review("owner/repo", 42, reviewers: %w[alice bob])).to eq(response)
    end

    it "translates Octokit errors raised by delegated methods" do
      allow(octokit_client).to receive(:repository)
        .with("owner/repo")
        .and_raise(Octokit::NotFound.new(status: 404, body: { message: "Not Found" }.to_json))

      expect { delegated_client.repository("owner/repo") }.to raise_error(GithubClient::NotFoundError)
    end
  end

  describe "#merge_pull_request" do
    let(:repo) { "owner/repo" }
    let(:merge_url) { "#{api_base}/repos/#{repo}/pulls/42/merge" }

    it "omits commit_message when none is provided" do
      stub = stub_request(:put, merge_url)
        .with do |request|
          body = JSON.parse(request.body)

          expect(body).to include("merge_method" => "squash")
          expect(body).not_to have_key("commit_message")
        end
        .to_return(
          status: 200,
          body: { merged: true }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      client.merge_pull_request(repo, 42, merge_method: "squash")

      expect(stub).to have_been_requested.once
    end

    it "includes commit_message when provided" do
      stub = stub_request(:put, merge_url)
        .with do |request|
          body = JSON.parse(request.body)

          expect(body).to include(
            "merge_method" => "squash",
            "commit_message" => "Custom merge message"
          )
        end
        .to_return(
          status: 200,
          body: { merged: true }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      client.merge_pull_request(repo, 42,
        merge_method: "squash",
        commit_message: "Custom merge message")

      expect(stub).to have_been_requested.once
    end

    it "includes the expected head SHA when provided" do
      stub = stub_request(:put, merge_url)
        .with { |request| JSON.parse(request.body)["sha"] == "abc123" }
        .to_return(status: 200, body: { merged: true }.to_json, headers: { "Content-Type" => "application/json" })

      client.merge_pull_request(repo, 42, expected_head_sha: "abc123")

      expect(stub).to have_been_requested.once
    end
  end

  describe "#dispatch_repository_event" do
    let(:repo) { "owner/repo" }
    let(:dispatch_url) { "#{api_base}/repos/#{repo}/dispatches" }

    it "posts the repository_dispatch event and payload" do
      stub = stub_request(:post, dispatch_url)
        .with(body: {
          event_type: "claude-review",
          client_payload: { pr_number: 42 }
        })
        .to_return(status: 204, body: "", headers: {})

      client.dispatch_repository_event(repo,
        event_type: "claude-review",
        client_payload: { pr_number: 42 })

      expect(stub).to have_been_requested.once
    end
  end

  describe "#repositories" do
    let(:repo_with_push) do
      { id: 1, full_name: "owner/repo1", name: "repo1", private: false,
        default_branch: "main", permissions: { admin: true, push: true, pull: true } }
    end
    let(:repo_without_push) do
      { id: 2, full_name: "owner/repo2", name: "repo2", private: false,
        default_branch: "main", permissions: { admin: false, push: false, pull: true } }
    end

    before do
      stub_request(:get, %r{#{api_base}/user/repos})
        .to_return(
          status: 200,
          body: [ repo_with_push, repo_without_push ].to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "fetches repos via GET /user/repos" do
      result = client.repositories

      expect(result.size).to eq(1)
      expect(result.first.full_name).to eq("owner/repo1")
    end

    it "filters to repos with push access" do
      result = client.repositories

      expect(result.map(&:full_name)).to eq([ "owner/repo1" ])
    end
  end

  # @spec PROJECT-CREATION-004
  describe "#organizations" do
    before do
      stub_request(:get, %r{#{api_base}/user/orgs})
        .to_return(
          status: 200,
          body: [ { login: "acme-org", id: 1 }, { login: "other-org", id: 2 } ].to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "fetches organizations via GET /user/orgs" do
      result = client.organizations

      expect(result.map(&:login)).to eq([ "acme-org", "other-org" ])
    end
  end

  # @spec PROJECT-CREATION-002
  describe "#create_repository" do
    let(:created_repo) do
      { id: 555_001, name: "fresh-start", full_name: "octocat/fresh-start",
        private: true, default_branch: "main",
        owner: { login: "octocat", id: 99 } }
    end

    it "creates a user repository via POST /user/repos" do
      stub_request(:post, "#{api_base}/user/repos")
        .to_return(status: 201, body: created_repo.to_json, headers: { "Content-Type" => "application/json" })

      result = client.create_repository("fresh-start", private: true)

      expect(result.name).to eq("fresh-start")
      expect(result.owner.login).to eq("octocat")
      expect(WebMock).to(have_requested(:post, "#{api_base}/user/repos").with { |req|
        body = JSON.parse(req.body)
        expect(body["name"]).to eq("fresh-start")
        expect(body["private"]).to be(true)
        expect(body["auto_init"]).to be(true)
        expect(body["organization"]).to be_nil
      })
    end

    it "creates an organization repository via POST /orgs/:org/repos" do
      stub_request(:post, "#{api_base}/orgs/acme-org/repos")
        .to_return(status: 201, body: created_repo.merge(full_name: "acme-org/fresh-start").to_json,
          headers: { "Content-Type" => "application/json" })

      result = client.create_repository("fresh-start", organization: "acme-org", description: "A fresh start")

      expect(result.full_name).to eq("acme-org/fresh-start")
      expect(WebMock).to(have_requested(:post, "#{api_base}/orgs/acme-org/repos").with { |req|
        body = JSON.parse(req.body)
        expect(body["description"]).to eq("A fresh start")
      })
    end

    it "raises ArgumentError for a blank repository name" do
      expect { client.create_repository("  ") }.to raise_error(ArgumentError, /cannot be blank/)
    end

    it "maps 404 to NotFoundError" do
      stub_request(:post, "#{api_base}/orgs/ghost-org/repos")
        .to_return(status: 404, body: { message: "Not Found" }.to_json, headers: { "Content-Type" => "application/json" })

      expect {
        client.create_repository("fresh-start", organization: "ghost-org")
      }.to raise_error(GithubClient::NotFoundError)
    end

    it "maps 403 without rate limit to ApiError" do
      stub_request(:post, "#{api_base}/user/repos")
        .to_return(status: 403, body: { message: "Repository creation restricted" }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect {
        client.create_repository("fresh-start")
      }.to raise_error(GithubClient::ApiError, /Repository creation restricted/)
    end
  end

  describe "#write_accessible?" do
    let(:repo) { "owner/repo" }

    context "when the token has write access" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/git/blobs")
          .to_return(
            status: 201,
            body: { sha: "abc123", url: "#{api_base}/repos/#{repo}/git/blobs/abc123" }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns true" do
        expect(client.write_accessible?(repo)).to be true
      end
    end

    context "when the token does not have write access" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/git/blobs")
          .to_return(status: 403, body: { message: "Resource not accessible by personal access token" }.to_json)
      end

      it "returns false" do
        expect(client.write_accessible?(repo)).to be false
      end
    end

    context "when the repo does not exist" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/git/blobs")
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "returns false" do
        expect(client.write_accessible?(repo)).to be false
      end
    end

    context "with repeated calls" do
      it "caches results per repo and does not repeat API calls" do
        stub = stub_request(:post, "#{api_base}/repos/#{repo}/git/blobs")
          .to_return(
            status: 201,
            body: { sha: "abc123", url: "#{api_base}/repos/#{repo}/git/blobs/abc123" }.to_json,
            headers: { "Content-Type" => "application/json" }
          )

        client.write_accessible?(repo)
        client.write_accessible?(repo)

        expect(stub).to have_been_requested.once
      end
    end
  end

  describe "#issues" do
    let(:repo) { "owner/repo" }

    context "when fetching all open issues" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/issues")
          .with(query: { state: "open" })
          .to_return(
            status: 200,
            body: [
              { id: 1, number: 1, title: "Issue 1", state: "open" },
              { id: 2, number: 2, title: "Issue 2", state: "open" }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns list of issues" do
        result = client.issues(repo)

        expect(result.size).to eq(2)
        expect(result.first.title).to eq("Issue 1")
      end
    end

    context "when filtering by labels" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/issues")
          .with(query: { state: "open", labels: "bug,help wanted" })
          .to_return(
            status: 200,
            body: [
              { id: 1, number: 1, title: "Bug Issue", state: "open" }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "filters issues by label string" do
        result = client.issues(repo, labels: "bug,help wanted")

        expect(result.size).to eq(1)
        expect(result.first.title).to eq("Bug Issue")
      end

      it "accepts label array" do
        result = client.issues(repo, labels: [ "bug", "help wanted" ])

        expect(result.size).to eq(1)
      end
    end

    context "when fetching closed issues" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/issues")
          .with(query: { state: "closed" })
          .to_return(
            status: 200,
            body: [].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns closed issues" do
        result = client.issues(repo, state: "closed")

        expect(result).to eq([])
      end
    end
  end

  describe "#all_issues" do
    let(:repo) { "owner/repo" }

    it "follows every page while preserving issue filters" do
      headers = { "Content-Type" => "application/json" }
      first_page_headers = headers.merge(
        "Link" => %(<#{api_base}/repos/#{repo}/issues?state=open&labels=pghero-overview&per_page=100&page=2>; rel="next")
      )
      stub_request(:get, "#{api_base}/repos/#{repo}/issues")
        .with(query: { state: "open", labels: "pghero-overview", per_page: "100" })
        .to_return(status: 200, body: [ { number: 1 } ].to_json, headers: first_page_headers)
      stub_request(:get, "#{api_base}/repos/#{repo}/issues")
        .with(query: { state: "open", labels: "pghero-overview", per_page: "100", page: "2" })
        .to_return(status: 200, body: [ { number: 101 } ].to_json, headers: headers)

      result = client.all_issues(repo, labels: "pghero-overview")

      expect(result.map(&:number)).to eq([ 1, 101 ])
      expect(client.client.auto_paginate).to be(false)
    end
  end

  describe "#issue_events" do
    let(:repo) { "owner/repo" }

    before do
      stub_request(:get, "#{api_base}/repos/#{repo}/issues/42/events")
        .with(query: { per_page: 100, page: 1 })
        .to_return(
          status: 200,
          body: [
            { event: "labeled", actor: { login: "viamin" }, label: { name: "paid-build" } }
          ].to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "returns issue events" do
      result = client.issue_events(repo, 42)

      expect(result.size).to eq(1)
      expect(result.first.event).to eq("labeled")
      expect(result.first.actor.login).to eq("viamin")
      expect(result.first.label.name).to eq("paid-build")
    end

    it "stops after max_pages to avoid unbounded API usage" do
      full_page = Array.new(100) { { event: "labeled", actor: { login: "bot" }, label: { name: "x" } } }

      stub_request(:get, "#{api_base}/repos/#{repo}/issues/99/events")
        .with(query: { per_page: 100, page: 1 })
        .to_return(status: 200, body: full_page.to_json, headers: { "Content-Type" => "application/json" })

      stub_request(:get, "#{api_base}/repos/#{repo}/issues/99/events")
        .with(query: { per_page: 100, page: 2 })
        .to_return(status: 200, body: full_page.to_json, headers: { "Content-Type" => "application/json" })

      page3_stub = stub_request(:get, "#{api_base}/repos/#{repo}/issues/99/events")
        .with(query: { per_page: 100, page: 3 })

      result = client.issue_events(repo, 99, max_pages: 2)

      expect(result.size).to eq(200)
      expect(page3_stub).not_to have_been_requested
    end
  end

  describe "#recent_issue_events" do # @spec TDD-PR-009
    let(:events_url) { "#{api_base}/repos/owner/repo/issues/42/events" }

    it "reads the newest page without walking the intervening history" do
      stub_request(:get, events_url).with(query: { per_page: 100, page: 1 })
        .to_return(status: 200, body: [ { id: 1 } ].to_json, headers: {
          "Content-Type" => "application/json",
          "Link" => "<#{events_url}?per_page=100&page=36>; rel=\"last\""
        })
      tail = stub_request(:get, events_url).with(query: { per_page: 100, page: 36 })
        .to_return(status: 200, body: [ { id: 3601 } ].to_json, headers: { "Content-Type" => "application/json" })

      expect(client.recent_issue_events("owner/repo", 42).map(&:id)).to eq([ 3601 ])
      expect(tail).to have_been_requested.once
    end

    it "returns the first page when there is no later page" do
      stub_request(:get, events_url).with(query: { per_page: 100, page: 1 })
        .to_return(status: 200, body: [ { id: 1 } ].to_json, headers: { "Content-Type" => "application/json" })
      expect(client.recent_issue_events("owner/repo", 42).map(&:id)).to eq([ 1 ])
    end
  end

  describe "#recent_repository_label_events" do # @spec TDD-PR-009
    let(:events_url) { "#{api_base}/repos/owner/repo/issues/events" }

    def stub_repository_event_page(page, events, has_next: false)
      headers = { "Content-Type" => "application/json" }
      headers["Link"] = "<#{events_url}?per_page=100&page=#{page + 1}>; rel=\"next\"" if has_next
      stub_request(:get, events_url).with(query: { per_page: 100, page: })
        .to_return(status: 200, body: events.to_json, headers:)
    end

    def approval_event(id, number:, action: "labeled")
      { id:, issue: { number: }, event: action, label: { name: "paid-tests-approved" },
        created_at: "2026-12-11T07:45:21Z" }
    end

    it "indexes each issue separately across both pages" do
      stub_repository_event_page(1, [ approval_event(2, number: 43) ], has_next: true)
      stub_repository_event_page(2, [ approval_event(1, number: 42) ])

      expect(client.recent_repository_label_events("owner/repo", "paid-tests-approved").transform_values(&:id)).to eq(42 => 1, 43 => 2)
    end

    it "keeps the latest label transition when a prior approval was removed" do
      stub_repository_event_page(1, [ approval_event(2, number: 42, action: "unlabeled"),
        approval_event(1, number: 42) ])

      expect(client.recent_repository_label_events("owner/repo", "paid-tests-approved").fetch(42).event).to eq("unlabeled")
    end

    it "stops after two pages when there is no matching event" do
      stub_repository_event_page(1, [], has_next: true)
      stub_repository_event_page(2, [], has_next: true)

      expect(client.recent_repository_label_events("owner/repo", "paid-tests-approved")).to be_empty
    end
  end

  describe "#pull_request" do
    let(:repo) { "owner/repo" }

    context "when pull request exists" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/pulls/42")
          .to_return(
            status: 200,
            body: {
              id: 1,
              number: 42,
              title: "Fix the bug",
              state: "open",
              html_url: "https://github.com/#{repo}/pull/42",
              head: { ref: "fix-the-bug", sha: "abc123" },
              base: { ref: "main" }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns pull request data" do
        result = client.pull_request(repo, 42)

        expect(result.number).to eq(42)
        expect(result.head.ref).to eq("fix-the-bug")
        expect(result.base.ref).to eq("main")
      end
    end

    context "when pull request does not exist" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/pulls/999")
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect { client.pull_request(repo, 999) }.to raise_error(GithubClient::NotFoundError)
      end
    end
  end

  describe "#create_pull_request" do
    let(:repo) { "owner/repo" }

    context "when successful" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/pulls")
          .with(
            body: {
              base: "main",
              head: "feature-branch",
              title: "Add new feature",
              body: "This PR adds a new feature"
            }.to_json
          )
          .to_return(
            status: 201,
            body: {
              id: 1,
              number: 42,
              title: "Add new feature",
              state: "open",
              html_url: "https://github.com/#{repo}/pull/42"
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "creates a pull request" do
        result = client.create_pull_request(
          repo,
          base: "main",
          head: "feature-branch",
          title: "Add new feature",
          body: "This PR adds a new feature"
        )

        expect(result.number).to eq(42)
        expect(result.title).to eq("Add new feature")
      end
    end

    context "when repository not found" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/pulls")
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect {
          client.create_pull_request(repo, base: "main", head: "feature", title: "PR")
        }.to raise_error(GithubClient::NotFoundError)
      end
    end
  end

  describe "#create_issue" do
    let(:repo) { "owner/repo" }

    context "when successful" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/issues")
          .with(
            body: hash_including(
              "title" => "Bug report",
              "body" => "There is a bug",
              "labels" => [ "paid-generated" ]
            )
          )
          .to_return(
            status: 201,
            body: {
              id: 1,
              number: 10,
              title: "Bug report",
              state: "open",
              html_url: "https://github.com/#{repo}/issues/10"
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "creates an issue" do
        result = client.create_issue(
          repo,
          title: "Bug report",
          body: "There is a bug",
          labels: [ "paid-generated" ]
        )

        expect(result.number).to eq(10)
        expect(result.title).to eq("Bug report")
      end
    end

    context "when repository not found" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/issues")
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect {
          client.create_issue(repo, title: "Issue")
        }.to raise_error(GithubClient::NotFoundError)
      end
    end
  end

  describe "#labels" do
    let(:repo) { "owner/repo" }

    before do
      stub_labels_page(
        query: hash_including("per_page" => "100"),
        labels: [
          { id: 1, name: "bug", color: "d73a4a" },
          { id: 2, name: "enhancement", color: "a2eeef" }
        ]
      )
    end

    it "returns list of labels" do
      result = client.labels(repo)

      expect(result.size).to eq(2)
      expect(result.first.name).to eq("bug")
    end

    it "follows pagination so labels beyond the first page are visible" do
      stub_labels_page(
        query: { "per_page" => "100" },
        labels: [ { id: 1, name: "bug", color: "d73a4a" } ],
        link: %(<#{api_base}/repos/#{repo}/labels?per_page=100&page=2>; rel="next")
      )
      stub_labels_page(
        query: { "per_page" => "100", "page" => "2" },
        labels: [ { id: 2, name: "P2", color: "ff9800" } ]
      )

      result = client.labels(repo)

      expect(result.map(&:name)).to eq(%w[bug P2])
    end

    it "temporarily enables auto_paginate and restores it" do
      expect(client.client.auto_paginate).to be false

      client.labels(repo)

      expect(client.client.auto_paginate).to be false
    end

    def stub_labels_page(query:, labels:, link: nil)
      headers = { "Content-Type" => "application/json" }
      headers["Link"] = link if link

      stub_request(:get, "#{api_base}/repos/#{repo}/labels")
        .with(query: query)
        .to_return(status: 200, body: labels.to_json, headers: headers)
    end
  end

  describe "#label" do
    let(:repo) { "owner/repo" }

    it "returns the label when it exists" do
      stub_request(:get, "#{api_base}/repos/#{repo}/labels/priority")
        .to_return(
          status: 200,
          body: { id: 3, name: "priority", color: "ff0000", description: "High priority" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      result = client.label(repo, "priority")

      expect(result.name).to eq("priority")
      expect(result.color).to eq("ff0000")
    end

    it "raises NotFoundError when the label does not exist" do
      stub_request(:get, "#{api_base}/repos/#{repo}/labels/missing")
        .to_return(
          status: 404,
          body: { message: "Not Found" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      expect { client.label(repo, "missing") }.to raise_error(GithubClient::NotFoundError)
    end
  end

  describe "#create_label" do
    let(:repo) { "owner/repo" }

    before do
      stub_request(:post, "#{api_base}/repos/#{repo}/labels")
        .with(
          body: hash_including("name" => "priority", "color" => "ff0000", "description" => "High priority")
        )
        .to_return(
          status: 201,
          body: { id: 3, name: "priority", color: "ff0000", description: "High priority" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "creates a new label" do
      result = client.create_label(repo, name: "priority", color: "ff0000", description: "High priority")

      expect(result.name).to eq("priority")
      expect(result.color).to eq("ff0000")
    end
  end

  describe "#update_label" do
    let(:repo) { "owner/repo" }

    before do
      stub_request(:patch, "#{api_base}/repos/#{repo}/labels/priority")
        .with(
          body: hash_including("color" => "00ff00", "description" => "Updated description")
        )
        .to_return(
          status: 200,
          body: { id: 3, name: "priority", color: "00ff00", description: "Updated description" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "updates an existing label's color and description" do
      result = client.update_label(repo, "priority", color: "00ff00", description: "Updated description")

      expect(result.color).to eq("00ff00")
      expect(result.description).to eq("Updated description")
    end
  end

  describe "#add_labels_to_issue" do
    let(:repo) { "owner/repo" }
    let(:issue_number) { 1 }

    before do
      stub_request(:post, "#{api_base}/repos/#{repo}/issues/#{issue_number}/labels")
        .with(body: [ "bug", "urgent" ].to_json)
        .to_return(
          status: 200,
          body: [
            { id: 1, name: "bug", color: "d73a4a" },
            { id: 2, name: "urgent", color: "ff0000" }
          ].to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "adds labels to an issue" do
      result = client.add_labels_to_issue(repo, issue_number, [ "bug", "urgent" ])

      expect(result.size).to eq(2)
      expect(result.map(&:name)).to contain_exactly("bug", "urgent")
    end
  end

  describe "#add_comment" do
    let(:repo) { "owner/repo" }
    let(:issue_number) { 1 }

    context "when successful" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/issues/#{issue_number}/comments")
          .with(body: { body: "PR created: https://github.com/owner/repo/pull/42" }.to_json)
          .to_return(
            status: 201,
            body: {
              id: 1,
              body: "PR created: https://github.com/owner/repo/pull/42",
              user: { login: "testuser" }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "creates a comment on the issue" do
        result = client.add_comment(repo, issue_number, "PR created: https://github.com/owner/repo/pull/42")

        expect(result.body).to eq("PR created: https://github.com/owner/repo/pull/42")
      end
    end

    context "when issue does not exist" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/issues/#{issue_number}/comments")
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect {
          client.add_comment(repo, issue_number, "comment")
        }.to raise_error(GithubClient::NotFoundError)
      end
    end
  end

  describe "#remove_label_from_issue" do
    let(:repo) { "owner/repo" }
    let(:issue_number) { 1 }

    before do
      stub_request(:delete, "#{api_base}/repos/#{repo}/issues/#{issue_number}/labels/bug")
        .to_return(
          status: 200,
          body: [
            { id: 2, name: "urgent", color: "ff0000" }
          ].to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "removes a label from an issue" do
      result = client.remove_label_from_issue(repo, issue_number, "bug")

      expect(result.size).to eq(1)
      expect(result.first.name).to eq("urgent")
    end

    it "normalizes an absent label to NotFoundError" do
      stub_request(:delete, "#{api_base}/repos/#{repo}/issues/#{issue_number}/labels/bug")
        .to_return(status: 404, body: { message: "Not Found" }.to_json)

      expect {
        client.remove_label_from_issue(repo, issue_number, "bug")
      }.to raise_error(GithubClient::NotFoundError)
    end

    it "records an absent label when removing several labels" do
      stub_request(:delete, "#{api_base}/repos/#{repo}/issues/#{issue_number}/labels/bug")
        .to_return(status: 404, body: { message: "Not Found" }.to_json)

      result = client.remove_labels_from_issue(repo, issue_number, [ "bug" ])

      expect(result).to include(removed: [], failed: [ { label: "bug", error: a_string_including("Not Found") } ])
    end
  end

  describe "#check_runs_for_ref" do
    let(:repo) { "owner/repo" }
    let(:ref) { "abc123" }

    context "when check runs exist" do
      let(:check_runs_payload) do
        [
          {
            id: 1, head_sha: "abc123", app: { slug: "github-actions" }, name: "rspec", status: "completed", conclusion: "failure",
            html_url: "https://github.com/owner/repo/runs/1",
            details_url: "https://github.com/owner/repo/actions/runs/100/job/1",
            output: { title: "RSpec", summary: "1 failure", text: "role root does not exist" }
          },
          {
            id: 2, name: "rubocop", status: "completed", conclusion: "success",
            html_url: "https://github.com/owner/repo/runs/2",
            details_url: "https://ci.example.com/jobs/2",
            output: { title: "Rubocop", summary: "Clean", text: "" }
          },
          {
            id: 3, name: "integration", status: "in_progress", conclusion: nil,
            html_url: "https://github.com/owner/repo/runs/3",
            details_url: "https://ci.example.com/jobs/3",
            output: nil
          }
        ]
      end

      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/commits/#{ref}/check-runs")
          .with(query: hash_including("per_page" => "100", "page" => "1"))
          .to_return(
            status: 200,
            body: { total_count: check_runs_payload.length, check_runs: check_runs_payload }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns check run names, statuses, conclusions, and URLs" do
        result = client.check_runs_for_ref(repo, ref)

        expect(result.first).to include(
          id: 1,
          name: "rspec",
          head_sha: "abc123",
          app_slug: "github-actions",
          conclusion: "failure",
          workflow_run_id: 100,
          job_id: "1"
        )
        expect(result.first[:output_text]).to include("1 failure")
        expect(result.second).to include(job_id: nil)
        expect(result.third).to include(output_text: "")
      end
    end

    # @spec STAGED-CI-010
    it "does not infer an Actions run from foreign or malformed job URLs" do
      urls = [
        "https://github.com/other/repo/actions/runs/100/job/1",
        "https://github.com.evil.example/owner/repo/actions/runs/100/job/1",
        "http://github.com/owner/repo/actions/runs/100/job/1",
        "https://github.com/owner/repo/actions/runs/100/job/1/extra",
        "https://github.com/owner/repo/actions/runs/0/job/1", nil
      ]
      stub_request(:get, "#{api_base}/repos/#{repo}/commits/#{ref}/check-runs")
        .with(query: hash_including("per_page" => "100", "page" => "1"))
        .to_return(status: 200, body: {
          total_count: urls.size,
          check_runs: urls.map.with_index { |url, id| { id: id, details_url: url } }
        }.to_json, headers: { "Content-Type" => "application/json" })

      expect(client.check_runs_for_ref(repo, ref).map { |check| check[:workflow_run_id] }).to all(be_nil)
    end

    context "when ref does not exist" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/commits/#{ref}/check-runs")
          .with(query: hash_including("per_page" => "100", "page" => "1"))
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect { client.check_runs_for_ref(repo, ref) }.to raise_error(GithubClient::NotFoundError)
      end
    end

    context "when check runs span multiple pages" do
      before do
        page1_runs = Array.new(100) { |i| { id: i + 1, name: "check-#{i + 1}", conclusion: "success" } }
        page2_runs = [ { id: 101, name: "check-101", conclusion: "failure" } ]

        stub_request(:get, "#{api_base}/repos/#{repo}/commits/#{ref}/check-runs")
          .with(query: hash_including("per_page" => "100", "page" => "1"))
          .to_return(
            status: 200,
            body: { total_count: 101, check_runs: page1_runs }.to_json,
            headers: { "Content-Type" => "application/json" }
          )

        stub_request(:get, "#{api_base}/repos/#{repo}/commits/#{ref}/check-runs")
          .with(query: hash_including("per_page" => "100", "page" => "2"))
          .to_return(
            status: 200,
            body: { total_count: 101, check_runs: page2_runs }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "paginates and collects all check runs" do
        result = client.check_runs_for_ref(repo, ref)

        expect(result.size).to eq(101)
        expect(result.last[:name]).to eq("check-101")
        expect(result.last[:conclusion]).to eq("failure")
      end
    end
  end

  describe "#workflow_runs_for_sha" do
    let(:repo) { "owner/repo" }
    let(:sha) { "abc123" }

    def stub_workflow_runs(workflow_runs, total_count: nil)
      total_count ||= workflow_runs.size
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/runs")
        .with(query: hash_including("head_sha" => sha, "per_page" => "100"))
        .to_return(
          status: 200,
          body: { total_count: total_count, workflow_runs: workflow_runs }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    context "when workflow runs exist" do
      before do
        stub_workflow_runs([
          { id: 11, workflow_id: 1, name: "CI", status: "completed", conclusion: "success",
            head_sha: sha, html_url: "https://github.com/owner/repo/actions/runs/11" },
          { id: 12, workflow_id: 2, name: "Lint", status: "completed", conclusion: "failure",
            head_sha: sha, html_url: "https://github.com/owner/repo/actions/runs/12" }
        ])
      end

      it "returns simplified workflow run hashes for the commit" do
        result = client.workflow_runs_for_sha(repo, sha)

        expect(result).to eq([
          { id: 11, workflow_id: 1, name: "CI", status: "completed", conclusion: "success",
            head_sha: sha, html_url: "https://github.com/owner/repo/actions/runs/11", superseded_run_ids: [] },
          { id: 12, workflow_id: 2, name: "Lint", status: "completed", conclusion: "failure",
            head_sha: sha, html_url: "https://github.com/owner/repo/actions/runs/12", superseded_run_ids: [] }
        ])
      end
    end

    context "when 'Re-run all jobs' has produced multiple runs for the same workflow" do
      before do
        # API returns newest first; the most recent re-run succeeded but the
        # original failed run is still present. Without dedup, the failure
        # would block a now-green merge.
        stub_workflow_runs([
          { id: 22, workflow_id: 1, name: "CI", status: "completed", conclusion: "success",
            head_sha: sha, html_url: "https://github.com/owner/repo/actions/runs/22" },
          { id: 11, workflow_id: 1, name: "CI", status: "completed", conclusion: "failure",
            head_sha: sha, html_url: "https://github.com/owner/repo/actions/runs/11" }
        ])
      end

      it "returns only the latest run per workflow_id" do
        result = client.workflow_runs_for_sha(repo, sha)

        expect(result.size).to eq(1)
        expect(result.first).to include(id: 22, conclusion: "success", superseded_run_ids: [ 11 ])
      end
    end

    # @spec STAGED-CI-010
    it "proves only same-workflow and exact-head supersession regardless of response order" do
      stub_workflow_runs([
        { id: 11, workflow_id: 1, head_sha: sha },
        { id: 12, workflow_id: 1, head_sha: "other" },
        { id: 13, workflow_id: 2, head_sha: sha },
        { id: 22, workflow_id: 1, head_sha: sha }
      ])

      runs = client.workflow_runs_for_sha(repo, sha)

      expect(runs.find { |run| run[:workflow_id] == 1 }).to include(id: 22, superseded_run_ids: [ 11 ])
      expect(runs.find { |run| run[:workflow_id] == 2 }).to include(superseded_run_ids: [])
    end

    # @spec STAGED-CI-010
    it "does not prove supersession from an incomplete response below the page limit" do
      stub_workflow_runs([
        { id: 11, workflow_id: 1, head_sha: sha },
        { id: 22, workflow_id: 1, head_sha: sha }
      ], total_count: 3)

      runs = client.workflow_runs_for_sha(repo, sha)

      expect(runs.first).to include(superseded_run_ids: [])
      expect(runs.last).to include(name: "truncated_results_sentinel", conclusion: "failure")
    end

    # @spec AUTO-MERGE-016
    context "with optional screenshot startup failures" do
      let(:repo) { "viamin/paid" }
      let(:workflow_path) { ".github/workflows/pr-screenshots-publish.yml" }
      let(:screenshot_run) do
        { id: 22, workflow_id: 2, name: "PR Screenshots Publish", path: workflow_path,
          status: "completed", conclusion: "startup_failure", head_sha: sha }
      end
      let(:ci_run) { { id: 11, workflow_id: 1, name: "CI", status: "completed", conclusion: "success", head_sha: sha } }
      let(:workflow_metadata) { { id: 2, path: workflow_path, state: "disabled_manually" } }

      def stub_workflow_state(body:, status: 200)
        stub_request(:get, "#{api_base}/repos/#{repo}/actions/workflows/2")
          .with(headers: { "Cache-Control" => "no-cache" })
          .to_return(status: status, body: body.to_json, headers: { "Content-Type" => "application/json" })
      end

      before do
        stub_workflow_runs([ ci_run, screenshot_run ])
        stub_workflow_state(body: workflow_metadata)
      end

      %w[pr-screenshots.yml pr-screenshots-publish.yml].each do |filename|
        context "with disabled #{filename}" do
          let(:workflow_path) { ".github/workflows/#{filename}" }

          it "excludes only the startup failure after an uncached identity-bound read" do
            expect(client.workflow_runs_for_sha(repo, sha)).to contain_exactly(hash_including(id: 11))
            expect(WebMock).to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2").once
          end
        end
      end

      it "normalizes the observed ref suffix without changing provider workflow identity" do
        screenshot_run[:path] += "@refs/heads/main"
        stub_workflow_runs([ ci_run, screenshot_run ])
        expect(client.workflow_runs_for_sha(repo, sha)).to contain_exactly(hash_including(id: 11))
        expect(WebMock).to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2").once
      end

      context "with another repository" do
        let(:repo) { "owner/repo" }

        it "retains the failure even when the workflow path matches" do
          expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22))
          expect(WebMock).not_to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2")
        end
      end

      [ "active", "disabled_inactivity", "disabled_fork", nil ].each do |state|
        context "with provider state #{state.inspect}" do
          let(:workflow_metadata) { { id: 2, path: workflow_path, state: state } }

          it "retains the blocking run" do
            expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22, conclusion: "startup_failure"))
          end
        end
      end

      [ nil, [], "invalid" ].each do |value|
        context "with malformed workflow metadata #{value.inspect}" do
          let(:workflow_metadata) { value }

          it "retains the blocking run" do
            expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22))
          end
        end
      end

      [ 999, "2", 2.0, nil ].each do |id|
        context "with provider workflow identity #{id.inspect}" do
          let(:workflow_metadata) { { id: id, path: workflow_path, state: "disabled_manually" } }

          it "retains the failure" do
            expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22))
          end
        end
      end

      it "retains mismatched provider paths" do
        workflow_metadata[:path] = ".github/workflows/security.yml"
        stub_workflow_state(body: workflow_metadata)
        expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22))
      end

      [ 403, 404, 503 ].each do |status|
        it "retains the complete inventory when optional metadata returns #{status}" do
          stub_workflow_state(body: { message: "Unavailable" }, status: status)
          expect(GithubHealthState).not_to receive(:current)
          expect(client.workflow_runs_for_sha(repo, sha)).to contain_exactly(hash_including(id: 11), hash_including(id: 22))
        end
      end

      it "preserves global authentication handling for expired credentials" do
        stub_workflow_state(body: { message: "Bad credentials" }, status: 401)
        expect { client.workflow_runs_for_sha(repo, sha) }.to raise_error(GithubClient::AuthenticationError)
      end

      it "preserves global rate-limit handling for HTTP 403" do
        reset_at = 30.minutes.from_now
        stub_workflow_state(body: { message: "API rate limit exceeded" }, status: 403)
        allow(client.client).to receive(:rate_limit)
          .and_return(instance_double(Octokit::RateLimit, resets_at: reset_at, remaining: 0, limit: 5000))
        expect { client.workflow_runs_for_sha(repo, sha) }.to raise_error(GithubClient::RateLimitError)
        expect(GithubHealthState.find_by(endpoint: health_endpoint)).to be_rate_limited
      end

      it "preserves global HTTP 429 errors with the installed Octokit classification" do
        stub_workflow_state(body: { message: "API rate limit exceeded" }, status: 429)
        expect { client.workflow_runs_for_sha(repo, sha) }.to raise_error(GithubClient::ApiError) { |error| expect(error.status).to eq(429) }
      end

      it "retains the inventory on optional transport failure without opening the shared circuit" do
        stub_request(:get, "#{api_base}/repos/#{repo}/actions/workflows/2").to_raise(Faraday::ConnectionFailed.new("unavailable"))
        expect(GithubHealthState).not_to receive(:current)
        expect(client.workflow_runs_for_sha(repo, sha)).to contain_exactly(hash_including(id: 11), hash_including(id: 22))
      end

      %w[failure cancelled action_required success].each do |conclusion|
        it "retains actual #{conclusion} observations" do
          screenshot_run[:conclusion] = conclusion
          stub_workflow_runs([ ci_run, screenshot_run ])
          expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22, conclusion: conclusion))
          expect(WebMock).not_to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2")
        end
      end

      %w[ci.yml system_tests.yml security.yml unknown.yml].each do |filename|
        context "with #{filename}" do
          let(:workflow_path) { ".github/workflows/#{filename}" }

          it "retains the workflow regardless of disabled state" do
            expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22))
            expect(WebMock).not_to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2")
          end
        end
      end

      it "retains mismatched HEAD observations" do
        screenshot_run[:head_sha] = "other"
        stub_workflow_runs([ ci_run, screenshot_run ])
        expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22))
        expect(WebMock).not_to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2")
      end

      [ [ :id, 0 ], [ :workflow_id, "2" ], [ :status, "queued" ] ].each do |field, value|
        it "retains malformed or incomplete run #{field}" do
          screenshot_run[field] = value
          stub_workflow_runs([ ci_run, screenshot_run ])
          expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(conclusion: "startup_failure"))
          expect(WebMock).not_to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2")
        end
      end

      [ 1, 3, "2", 2.0, nil ].each do |count|
        it "retains all evidence with incomplete or invalid total #{count.inspect}" do
          stub_request(:get, "#{api_base}/repos/#{repo}/actions/runs")
            .with(query: hash_including("head_sha" => sha, "per_page" => "100"))
            .to_return(status: 200, body: { total_count: count, workflow_runs: [ ci_run, screenshot_run ] }.to_json,
              headers: { "Content-Type" => "application/json" })
          expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22), hash_including(name: "truncated_results_sentinel"))
          expect(WebMock).not_to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2")
        end
      end

      it "does not make failed CI green when an optional startup is excluded" do
        ci_run[:conclusion] = "failure"
        stub_workflow_runs([ ci_run, screenshot_run ])
        runs = client.workflow_runs_for_sha(repo, sha)
        expect(runs).to contain_exactly(hash_including(id: 11, conclusion: "failure"))
        expect(Reviews::ChecksStatus.all_green?(runs)).to be(false)
      end

      it "restores ordinary handling immediately after re-enablement" do
        expect(client.workflow_runs_for_sha(repo, sha)).to contain_exactly(hash_including(id: 11))
        stub_workflow_state(body: workflow_metadata.merge(state: "active"))
        expect(client.workflow_runs_for_sha(repo, sha)).to include(hash_including(id: 22))
        expect(WebMock).to have_requested(:get, "#{api_base}/repos/#{repo}/actions/workflows/2").twice
      end
    end

    context "when no workflow runs exist for the commit" do
      before { stub_workflow_runs([]) }

      it "returns an empty array" do
        expect(client.workflow_runs_for_sha(repo, sha)).to eq([])
      end
    end

    context "when total_count exceeds the per-page limit" do
      before do
        stub_workflow_runs(
          [ { id: 1, workflow_id: 1, name: "CI", status: "completed", conclusion: "success",
              head_sha: sha, html_url: "https://example" } ],
          total_count: 250
        )
      end

      it "logs a pagination_truncated warning" do
        allow(Rails.logger).to receive(:warn)

        client.workflow_runs_for_sha(repo, sha)

        expect(Rails.logger).to have_received(:warn).with(
          hash_including(message: "github_client.workflow_runs_pagination_truncated", total_count: 250)
        )
      end

      it "appends a non-green sentinel so callers refuse to merge on partial data" do
        allow(Rails.logger).to receive(:warn)

        runs = client.workflow_runs_for_sha(repo, sha)
        sentinel = runs.find { |r| r[:name] == "truncated_results_sentinel" }

        expect(sentinel).to be_present
        expect(sentinel[:conclusion]).to eq("failure")
      end
    end

    context "when the token cannot read Actions" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/actions/runs")
          .with(query: hash_including("head_sha" => sha))
          .to_return(
            status: 403,
            body: { message: "Resource not accessible by personal access token" }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises ApiError with status 403" do
        expect { client.workflow_runs_for_sha(repo, sha) }
          .to raise_error(GithubClient::ApiError) { |e| expect(e.status).to eq(403) }
      end
    end
  end

  describe "#check_run_log" do
    let(:repo) { "owner/repo" }

    # @spec GITHUB-SYNC-021
    it "downloads an approved signed Actions log without forwarding Authorization" do
      api_stub = stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .with(headers: { "Authorization" => "token #{token}" })
        .to_return(
          status: 302,
          headers: { "Location" => "https://results.blob.core.windows.net/logs/789?sig=redacted" }
        )
      log_stub = stub_request(:get, "https://results.blob.core.windows.net/logs/789?sig=redacted")
        .with { |request| request.headers["Authorization"].nil? }
        .to_return(status: 200, body: "Failure/Error: expected true")

      result = client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")

      expect(result).to eq("Failure/Error: expected true")
      expect(api_stub).to have_been_requested.once
      expect(log_stub).to have_been_requested.once
    end

    # @spec GITHUB-SYNC-021
    it "rejects an unapproved redirect target without exposing its signed query" do
      signed_url = "https://attacker.example/log?sig=secret-signature"
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 302, headers: { "Location" => signed_url })

      expect do
        client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")
      end.to raise_error(GithubClient::ApiError) { |error| expect(error.message).not_to include("secret-signature") }

      expect(a_request(:get, signed_url)).not_to have_been_requested
    end

    # @spec GITHUB-SYNC-021
    it "surfaces expired signed-log downloads without exposing their query" do
      signed_url = "https://results.blob.core.windows.net/logs/789?sig=expired-signature"
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 302, headers: { "Location" => signed_url })
      stub_request(:get, signed_url).to_return(status: 403, body: "AuthenticationFailed")

      expect do
        client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")
      end.to raise_error(GithubClient::ApiError) { |error|
        expect(error.status).to eq(403)
        expect(error.message).not_to include("expired-signature")
      }
    end

    # @spec GITHUB-SYNC-021
    it "does not follow redirects from the signed-log target" do
      signed_url = "https://results.blob.core.windows.net/logs/789?sig=redacted"
      redirected_url = "https://attacker.example/log?sig=secret-signature"
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 302, headers: { "Location" => signed_url })
      stub_request(:get, signed_url).to_return(status: 302, headers: { "Location" => redirected_url })

      expect do
        client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")
      end.to raise_error(GithubClient::ApiError, /status 302/)

      expect(a_request(:get, redirected_url)).not_to have_been_requested
    end

    # @spec GITHUB-SYNC-021
    it "rejects oversized signed-log downloads" do
      signed_url = "https://results.blob.core.windows.net/logs/789?sig=redacted"
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 302, headers: { "Location" => signed_url })
      stub_request(:get, signed_url)
        .to_return(status: 200, headers: { "Content-Length" => (GithubClient::MAX_ACTIONS_LOG_BYTES + 1).to_s })

      expect do
        client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")
      end.to raise_error(GithubClient::ApiError, /exceeded configured size limit/)
    end

    # @spec GITHUB-SYNC-021
    it "stops a signed-log download that keeps dripping chunks within the socket timeout" do
      signed_url = "https://results.blob.core.windows.net/logs/789?sig=redacted"
      response = Net::HTTPOK.new("1.1", "200", "OK")
      http = instance_double(Net::HTTP)
      stub_const("GithubClient::ACTIONS_LOG_TOTAL_TIMEOUT", 0.01)
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 302, headers: { "Location" => signed_url })
      allow(Net::HTTP).to receive(:start).and_yield(http)
      allow(http).to receive(:request).and_yield(response)
      allow(response).to receive(:read_body) do |&consume|
        loop do
          consume.call("x")
          Thread.pass
        end
      end

      expect { client.check_run_log(repo, job_id: 789) }
        .to raise_error(GithubClient::ApiError, "Actions job log download request failed")
    end

    # @spec GITHUB-SYNC-021
    it "refreshes an expired GitHub credential before obtaining the log redirect" do
      refreshed_token = "ghp_refreshed_token_123456789012345678901234"
      refresh = -> { refreshed_token }
      refreshing_client = described_class.new(token:, token_refresher: refresh)
      signed_url = "https://results.blob.core.windows.net/logs/789?sig=redacted"
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .with(headers: { "Authorization" => "token #{token}" })
        .to_return(status: 401)
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .with(headers: { "Authorization" => "token #{refreshed_token}" })
        .to_return(status: 302, headers: { "Location" => signed_url })
      stub_request(:get, signed_url).to_return(status: 200, body: "refreshed log")

      expect(refreshing_client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789"))
        .to eq("refreshed log")
    end

    # @spec GITHUB-SYNC-021
    it "preserves GitHub rate-limit errors from the authenticated API hop" do
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 403, headers: { "X-RateLimit-Remaining" => "0", "X-RateLimit-Reset" => "1" })

      expect do
        client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")
      end.to raise_error(GithubClient::RateLimitError)
    end

    # @spec GITHUB-SYNC-021
    it "treats a secondary rate limit 403 with Retry-After as a rate limit, not a permission failure" do
      reset_time = 1.hour.from_now.to_i
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(
          status: 403,
          body: { message: "You have exceeded a secondary rate limit" }.to_json,
          headers: { "X-RateLimit-Remaining" => "42", "X-RateLimit-Reset" => reset_time.to_s, "Retry-After" => "30" }
        )

      expect do
        client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")
      end.to raise_error(GithubClient::RateLimitError)

      state = GithubHealthState.find_by(endpoint: health_endpoint)
      expect(state).to be_rate_limited
      expect(state.rate_limited_until).to be_within(2.seconds).of(30.seconds.from_now)
    end

    # @spec GITHUB-SYNC-021
    it "honors a secondary Retry-After deadline without a primary reset header" do
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 403, headers: { "Retry-After" => "30", "X-RateLimit-Remaining" => "42" })

      expect { client.check_run_log(repo, job_id: 789) }
        .to raise_error(GithubClient::RateLimitError) { |error|
          expect(error.reset_at).to be_within(2.seconds).of(30.seconds.from_now)
        }
      expect(GithubHealthState.find_by(endpoint: health_endpoint)).to be_rate_limited
    end

    # @spec GITHUB-SYNC-021
    it "uses the health-state cooldown when a 429 has no reset headers" do
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs").to_return(status: 429)

      expect { client.check_run_log(repo, job_id: 789) }.to raise_error(GithubClient::RateLimitError)
      state = GithubHealthState.find_by(endpoint: health_endpoint)
      expect(state).to be_rate_limited
      expect(state.rate_limited_until).to be_within(2.seconds).of(1.minute.from_now)
    end

    # @spec GITHUB-SYNC-021
    it "treats a 429 on the authenticated API hop as a rate limit" do
      reset_time = 1.hour.from_now.to_i
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 429, headers: { "X-RateLimit-Remaining" => "0", "X-RateLimit-Reset" => reset_time.to_s })

      expect do
        client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")
      end.to raise_error(GithubClient::RateLimitError)

      expect(GithubHealthState.find_by(endpoint: health_endpoint)).to be_rate_limited
    end

    # @spec GITHUB-SYNC-021
    it "records a health failure when the authenticated API hop fails at the network level" do
      stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_raise(Faraday::ConnectionFailed.new("connection reset"))

      expect do
        client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")
      end.to raise_error(GithubClient::ApiError, /Faraday::ConnectionFailed/)

      state = GithubHealthState.find_by(endpoint: health_endpoint)
      expect(state).to be_present
      expect(state.failure_count).to eq(1)
    end

    it "fetches GitHub Actions job logs for a check run details URL" do
      stub = stub_request(:get, "#{api_base}/repos/#{repo}/actions/jobs/789/logs")
        .to_return(status: 200, body: "Failure/Error: expected true", headers: { "Content-Type" => "text/plain" })

      result = client.check_run_log(repo, details_url: "https://github.com/owner/repo/actions/runs/456/job/789")

      expect(result).to eq("Failure/Error: expected true")
      expect(stub).to have_been_requested.once
    end

    it "returns an empty string for non-Actions checks" do
      expect(client.check_run_log(repo, details_url: "https://example.com/build/1")).to eq("")
    end
  end

  describe "#rerun_workflow_run_failed_jobs" do
    let(:repo) { "owner/repo" }

    it "posts to the rerun-failed-jobs endpoint" do
      stub = stub_request(:post, "#{api_base}/repos/#{repo}/actions/runs/12345/rerun-failed-jobs")
        .to_return(status: 201, body: "{}", headers: { "Content-Type" => "application/json" })

      result = client.rerun_workflow_run_failed_jobs(repo, "12345")

      expect(result).to be true
      expect(stub).to have_been_requested.once
    end

    it "raises an error when the API returns 403" do
      stub_request(:post, "#{api_base}/repos/#{repo}/actions/runs/12345/rerun-failed-jobs")
        .to_return(status: 403, body: { message: "Forbidden" }.to_json)

      expect { client.rerun_workflow_run_failed_jobs(repo, "12345") }
        .to raise_error(GithubClient::Error)
    end
  end

  describe "#issue_comments" do
    let(:repo) { "owner/repo" }

    context "when comments exist" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/issues/42/comments")
          .with(query: hash_including("per_page" => "100"))
          .to_return(
            status: 200,
            body: [
              { id: 1, body: "Looks good", user: { login: "reviewer" } },
              { id: 2, body: "Please fix", user: { login: "maintainer" } }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns comments" do
        result = client.issue_comments(repo, 42)

        expect(result.size).to eq(2)
        expect(result.first.body).to eq("Looks good")
        expect(result.first.user.login).to eq("reviewer")
      end
    end

    context "when fetching comments" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/issues/42/comments")
          .with(query: hash_including("per_page" => "100"))
          .to_return(
            status: 200,
            body: [ { id: 1, body: "Comment", user: { login: "user" } } ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "temporarily enables auto_paginate and restores it" do
        expect(client.client.auto_paginate).to be false
        client.issue_comments(repo, 42)
        expect(client.client.auto_paginate).to be false
      end
    end
  end

  describe "#recent_issue_comments" do
    let(:repo) { "owner/repo" }

    context "when the comment list fits in a single page" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/issues/42/comments")
          .with(query: hash_including("per_page" => "100", "page" => "1"))
          .to_return(
            status: 200,
            body: [
              { id: 1, body: "First comment", user: { login: "reviewer" } },
              { id: 2, body: "Second comment", user: { login: "maintainer" } }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns the first-page result without a follow-up request" do
        result = client.recent_issue_comments(repo, 42)

        expect(result.size).to eq(2)
        expect(result.map(&:body)).to contain_exactly("First comment", "Second comment")
        expect(client.client.auto_paginate).to be false
      end

      it "marks the result as single-page" do
        result = client.recent_issue_comments(repo, 42)

        expect(result.multi_page?).to be false
        expect(result.older_pages_available?).to be false
      end
    end

    context "when the comment list spans multiple pages" do
      # The /issues/:number/comments endpoint returns comments in ascending
      # order and ignores sort/direction params, so the first page is the
      # OLDEST comments. To get the most recent comments in a bounded
      # request, recent_issue_comments must follow the Link: last rel.
      before do
        link_header = %(<#{api_base}/repos/#{repo}/issues/42/comments?page=2&per_page=100>; rel="next", ) +
          %(<#{api_base}/repos/#{repo}/issues/42/comments?page=5&per_page=100>; rel="last")

        stub_request(:get, "#{api_base}/repos/#{repo}/issues/42/comments")
          .with(query: hash_including("per_page" => "100", "page" => "1"))
          .to_return(
            status: 200,
            body: [ { id: 1, body: "Very old comment", user: { login: "reviewer" } } ].to_json,
            headers: { "Content-Type" => "application/json", "Link" => link_header }
          )

        stub_request(:get, "#{api_base}/repos/#{repo}/issues/42/comments")
          .with(query: hash_including("per_page" => "100", "page" => "5"))
          .to_return(
            status: 200,
            body: [
              { id: 401, body: "Newer comment", user: { login: "maintainer" } },
              { id: 402, body: "Newest comment", user: { login: "maintainer" } }
            ].to_json,
            headers: {
              "Content-Type" => "application/json",
              "Link" => %(<#{api_base}/repos/#{repo}/issues/42/comments?page=4&per_page=100>; rel="prev")
            }
          )
      end

      it "follows the Link: last rel and returns the last-page comments, not the first" do
        result = client.recent_issue_comments(repo, 42)

        expect(result.size).to eq(2)
        expect(result.map(&:body)).to contain_exactly("Newer comment", "Newest comment")
        expect(result.map(&:body)).not_to include("Very old comment")
      end

      it "marks the result as multi-page with next_older_page_url" do
        result = client.recent_issue_comments(repo, 42)

        expect(result.multi_page?).to be true
        expect(result.older_pages_available?).to be true
        expect(result.next_older_page_url).to eq("#{api_base}/repos/#{repo}/issues/42/comments?page=4&per_page=100")
      end

      it "can include a bounded trailing window of recent pages" do
        stub_request(:get, "#{api_base}/repos/#{repo}/issues/42/comments?page=4&per_page=100")
          .to_return(
            status: 200,
            body: [
              { id: 301, body: "Older recent comment", user: { login: "maintainer" } }
            ].to_json,
            headers: {
              "Content-Type" => "application/json",
              "Link" => %(<#{api_base}/repos/#{repo}/issues/42/comments?page=3&per_page=100>; rel="prev", ) +
                %(<#{api_base}/repos/#{repo}/issues/42/comments?page=5&per_page=100>; rel="next")
            }
          )

        result = client.recent_issue_comments(repo, 42, pages: 2)

        expect(result.map(&:body)).to eq([ "Older recent comment", "Newer comment", "Newest comment" ])
        expect(result.multi_page?).to be true
        expect(result.older_pages_available?).to be true
      end

      it "marks the result when the fetched window already includes the oldest page" do
        stub_request(:get, "#{api_base}/repos/#{repo}/issues/42/comments?page=4&per_page=100")
          .to_return(
            status: 200,
            body: [
              { id: 301, body: "Older recent comment", user: { login: "maintainer" } }
            ].to_json,
            headers: {
              "Content-Type" => "application/json",
              "Link" => %(<#{api_base}/repos/#{repo}/issues/42/comments?page=5&per_page=100>; rel="next")
            }
          )

        result = client.recent_issue_comments(repo, 42, pages: 5)

        expect(result.map(&:body)).to eq([ "Older recent comment", "Newer comment", "Newest comment" ])
        expect(result.multi_page?).to be true
        expect(result.older_pages_available?).to be false
        expect(result.next_older_page_url).to be_nil
      end
    end
  end

  describe "#fetch_issue_comment_page" do
    let(:repo) { "owner/repo" }

    it "fetches a single page by URL and exposes pagination metadata" do
      page_url = "#{api_base}/repos/#{repo}/issues/42/comments?page=3&per_page=100"
      prev_url = "#{api_base}/repos/#{repo}/issues/42/comments?page=2&per_page=100"

      stub_request(:get, page_url)
        .to_return(
          status: 200,
          body: [
            { id: 301, body: "Page 3 comment", user: { login: "dev" } }
          ].to_json,
          headers: {
            "Content-Type" => "application/json",
            "Link" => %(<#{prev_url}>; rel="prev")
          }
        )

      result = client.fetch_issue_comment_page(page_url)

      expect(result.size).to eq(1)
      expect(result.first.body).to eq("Page 3 comment")
      expect(result.older_pages_available?).to be true
      expect(result.next_older_page_url).to eq(prev_url)
    end

    it "returns nil next_older_page_url when no prev link exists" do
      page_url = "#{api_base}/repos/#{repo}/issues/42/comments?page=1&per_page=100"

      stub_request(:get, page_url)
        .to_return(
          status: 200,
          body: [
            { id: 1, body: "First page comment", user: { login: "dev" } }
          ].to_json,
          headers: { "Content-Type" => "application/json" }
        )

      result = client.fetch_issue_comment_page(page_url)

      expect(result.older_pages_available?).to be false
      expect(result.next_older_page_url).to be_nil
    end
  end

  describe "#dependabot_alerts" do
    let(:repo) { "owner/repo" }

    before do
      stub_request(:get, "#{api_base}/repos/#{repo}/dependabot/alerts")
        .with(query: { state: "open", per_page: 100 })
        .to_return(
          status: 200,
          body: [
            {
              number: 41, state: "open",
              dependency: { package: { name: "brace-expansion", ecosystem: "npm" }, manifest_path: "package-lock.json" },
              security_advisory: { ghsa_id: "GHSA-test", cve_id: "CVE-2026-1" },
              security_vulnerability: { first_patched_version: { identifier: "5.0.6" } }
            }
          ].to_json,
          headers: { "Content-Type" => "application/json" }
        )
      stub_request(:post, "#{api_base}/graphql")
        .to_return(
          status: 200,
          body: {
            data: {
              repository: {
                vulnerabilityAlerts: {
                  nodes: [
                    {
                      number: 41,
                      dependabotUpdate: {
                        pullRequest: {
                          number: 42, url: "https://github.com/#{repo}/pull/42", state: "OPEN", mergedAt: nil
                        }
                      }
                    }
                  ],
                  pageInfo: { hasNextPage: false, endCursor: nil }
                }
              }
            }
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    # @spec DEPENDABOT-COVERAGE-001
    it "uses the GraphQL Dependabot update as remediation PR evidence" do
      result = client.dependabot_alerts(repo)

      expect(result).to include(hash_including(
        number: 41,
        remediation_pull_requests: [ { number: 42, url: "https://github.com/#{repo}/pull/42", state: "open", merged_at: nil } ]
      ))
    end

    # @spec DEPENDABOT-COVERAGE-001
    it "does not fetch remediation PR evidence when there are no open alerts" do
      stub_request(:get, "#{api_base}/repos/#{repo}/dependabot/alerts")
        .with(query: { state: "open", per_page: 100 })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      expect(client.dependabot_alerts(repo)).to eq([])
      expect(a_request(:post, "#{api_base}/graphql")).not_to have_been_requested
    end
  end

  describe "Dependabot vulnerability-alert configuration" do
    let(:repo) { "owner/repo" }
    let(:path) { "#{api_base}/repos/#{repo}/vulnerability-alerts" }

    # @spec DEPENDABOT-COVERAGE-002
    it "checks whether vulnerability alerts are already enabled" do
      stub_request(:get, path).to_return(status: 204)

      expect(client.dependabot_alerts_enabled?(repo)).to be(true)
    end

    # @spec DEPENDABOT-COVERAGE-002
    # @spec GITHUB-SYNC-017
    it "raises on 404 so a fallback wrapper can retry the read before callers conclude alerts are disabled" do
      stub_request(:get, path).to_return(status: 404, body: { message: "Not Found" }.to_json)

      expect { client.dependabot_alerts_enabled?(repo) }.to raise_error(GithubClient::NotFoundError)
    end

    # @spec DEPENDABOT-COVERAGE-002
    it "enables vulnerability alerts through GitHub's repository endpoint" do
      stub_request(:put, path).to_return(status: 204)

      expect(client.enable_dependabot_alerts(repo)).to be(true)
    end
  end

  describe "#review_threads" do
    let(:repo) { "owner/repo" }

    context "when threads exist" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  pullRequest: {
                    reviewThreads: {
                      nodes: [
                        {
                          id: "thread_1",
                          isResolved: false,
                          firstComment: {
                            nodes: [
                              { id: "comment_1", body: "Fix this", path: "app/model.rb", line: 10, createdAt: "2026-12-07T12:00:00Z",
                                author: { login: "reviewer" } }
                            ]
                          },
                          recentComments: {
                            totalCount: 1,
                            nodes: [
                              { id: "comment_1", body: "Fix this", path: "app/model.rb", line: 10, createdAt: "2026-12-07T12:00:00Z",
                                author: { login: "reviewer" } }
                            ]
                          }
                        },
                        {
                          id: "thread_2",
                          isResolved: true,
                          firstComment: {
                            nodes: [
                              { id: "comment_2", body: "Done", path: "app/view.rb", line: nil, originalLine: 5,
                                author: { login: "author" } }
                            ]
                          },
                          recentComments: {
                            totalCount: 1,
                            nodes: [
                              { id: "comment_2", body: "Done", path: "app/view.rb", line: nil, originalLine: 5,
                                author: { login: "author" } }
                            ]
                          }
                        }
                      ]
                    }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "preserves existing review-thread receipt digests" do # @spec FOCUSED-RUN-011
        thread = client.review_threads(repo, 42).first
        legacy_thread = thread.merge(comments: thread.fetch(:comments).map { |comment|
          comment.merge(created_at: "2026-12-07T12:00:00Z")
        })

        expect(ReviewThreads::ContentDigest.call(thread)).to eq(ReviewThreads::ContentDigest.call(legacy_thread))
      end

      it "keeps the original location separate when GitHub clears the current line" do # @spec FOCUSED-RUN-019
        comment = client.review_threads(repo, 42).last[:comments].first
        expect(comment).to include(line: nil, original_line: 5)
        expect(a_request(:post, "#{api_base}/graphql").with(body: /originalLine/)).to have_been_made
      end

      it "returns threads with resolution status and comments" do
        result = client.review_threads(repo, 42)

        expect(result.size).to eq(2)
        expect(result.first[:id]).to eq("thread_1")
        expect(result.first[:is_resolved]).to be false
        expect(result.first).to include(comment_count: 1, original_comment_id: "comment_1")
        expect(result.first[:comments].first[:id]).to eq("comment_1")
        expect(result.first[:comments].first[:body]).to eq("Fix this")
        expect(result.first[:comments].first[:path]).to eq("app/model.rb")
        expect(result.first[:comments].first[:line]).to eq(10)
        expect(result.first[:comments].first).to include(
          author: "reviewer",
          created_at: "2026-12-07T12:00:00Z"
        )

        expect(result.last[:is_resolved]).to be true
      end
    end

    # @spec FOCUSED-RUN-011
    context "when a thread has more comments than the recent-comment window" do
      it "paginates the complete thread instead of treating it as incomplete" do
        stub_long_thread_response(api_base, first_comments: [ { id: "original", body: "Original finding" } ])
        stub_review_thread_comment_page(api_base)

        comments = client.review_threads(repo, 42).first[:comments]

        expect(comments.size).to eq(52)
        expect(comments.first[:id]).to eq("original")
        expect(comments.last[:id]).to eq("reply_51")
      end

      it "fails closed when GitHub omits the original finding" do
        stub_long_thread_response(api_base, first_comments: [])

        expect { client.review_threads(repo, 42) }
          .to raise_error(GithubClient::IncompleteTreeError, /omitted its original comment/)
      end

      # @spec FOCUSED-RUN-011
      it "fails closed when comment pagination repeats a cursor" do
        stub_long_thread_response(api_base, first_comments: [ { id: "original", body: "Original finding" } ])
        pagination = stub_repeated_review_thread_cursor(api_base)

        expect { client.review_threads(repo, 42) }
          .to raise_error(GithubClient::IncompleteTreeError, /repeated cursor/)
        expect(pagination).to have_been_requested.twice
      end

      # @spec FOCUSED-RUN-011
      it "fails closed when complete thread evidence exceeds the finite comment budget" do
        stub_long_thread_response(api_base, first_comments: [ { id: "original", body: "Original finding" } ])
        stub_oversized_review_thread_page(api_base)

        expect { client.review_threads(repo, 42) }
          .to raise_error(GithubClient::IncompleteTreeError, /evidence budget/)
      end

      # @spec FOCUSED-RUN-011
      it "fails closed without issuing a request beyond the page budget" do
        stub_long_thread_response(api_base, first_comments: [ { id: "original", body: "Original finding" } ])
        pagination = stub_review_thread_pages_to_limit(api_base)

        expect { client.review_threads(repo, 42) }
          .to raise_error(GithubClient::IncompleteTreeError, /page budget/)
        expect(pagination).to have_been_requested.times(GithubClient::REVIEW_THREAD_MAX_PAGES)
      end

      # @spec FOCUSED-RUN-011
      it "fails closed when serialized thread evidence exceeds the byte budget" do
        stub_long_thread_response(api_base, first_comments: [ { id: "original", body: "Original finding" } ])
        stub_oversized_review_thread_body(api_base)

        expect { client.review_threads(repo, 42) }
          .to raise_error(GithubClient::IncompleteTreeError, /evidence budget/)
      end

      def stub_long_thread_response(api_base, first_comments:)
        stub_request(:post, "#{api_base}/graphql").to_return(
          status: 200,
          body: { data: { repository: { pullRequest: { reviewThreads: { nodes: [
            {
              id: "thread_1", isResolved: false, firstComment: { nodes: first_comments },
              recentComments: { totalCount: 52, nodes: [ { id: "reply_2", body: "Latest reply" } ] }
            }
          ] } } } } }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
      end

      def stub_review_thread_comment_page(api_base)
        comments = [ { id: "original", body: "Original finding" } ] +
          Array.new(51) { |index| { id: "reply_#{index + 1}", body: "More context" } }

        stub_request(:post, "#{api_base}/graphql")
          .with { |request| request.body.include?("PullRequestReviewThread") }
          .to_return(
            status: 200,
            body: { data: { node: { comments: {
              nodes: comments,
              pageInfo: { hasNextPage: false, endCursor: nil }
            } } } }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      def stub_repeated_review_thread_cursor(api_base)
        page = lambda do |cursor|
          {
            status: 200,
            body: { data: { node: { comments: {
              nodes: [ { id: "comment_#{cursor}", body: "Context" } ],
              pageInfo: { hasNextPage: true, endCursor: "same-cursor" }
            } } } }.to_json,
            headers: { "Content-Type" => "application/json" }
          }
        end

        stub_request(:post, "#{api_base}/graphql")
          .with { |request| request.body.include?("PullRequestReviewThread") }
          .to_return(page.call("first"), page.call("second"))
      end

      def stub_oversized_review_thread_page(api_base)
        comments = Array.new(GithubClient::REVIEW_THREAD_MAX_COMMENTS + 1) do |index|
          { id: "comment_#{index}", body: "Context" }
        end
        stub_request(:post, "#{api_base}/graphql")
          .with { |request| request.body.include?("PullRequestReviewThread") }
          .to_return(
            status: 200,
            body: { data: { node: { comments: {
              nodes: comments,
              pageInfo: { hasNextPage: false, endCursor: nil }
            } } } }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      def stub_review_thread_pages_to_limit(api_base)
        pages = Array.new(GithubClient::REVIEW_THREAD_MAX_PAGES) do |index|
          {
            status: 200,
            body: { data: { node: { comments: {
              nodes: [ { id: "comment_#{index}", body: "Context" } ],
              pageInfo: { hasNextPage: true, endCursor: "cursor_#{index}" }
            } } } }.to_json,
            headers: { "Content-Type" => "application/json" }
          }
        end
        stub_request(:post, "#{api_base}/graphql")
          .with { |request| request.body.include?("PullRequestReviewThread") }
          .to_return(*pages)
      end

      def stub_oversized_review_thread_body(api_base)
        stub_request(:post, "#{api_base}/graphql")
          .with { |request| request.body.include?("PullRequestReviewThread") }
          .to_return(
            status: 200,
            body: { data: { node: { comments: {
              nodes: [ { id: "original", body: "x" * (GithubClient::REVIEW_THREAD_MAX_BYTES + 1) } ],
              pageInfo: { hasNextPage: false, endCursor: nil }
            } } } }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end
    end

    # @spec GITHUB-SYNC-017
    context "when the App cannot access review threads" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              errors: [
                { message: "Resource not accessible by integration for this repository" }
              ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises a permission-shaped error so the PAT wrapper retries the read" do
        expect { client.review_threads(repo, 42) }.to raise_error(GithubClient::ApiError) { |error|
          expect(error.status).to eq(403)
          expect(error.message).to include("Resource not accessible by integration for this repository")
        }
      end
    end
  end

  describe "#detailed_pull_request_files" do
    # @spec REVIEW-VERIFY-007
    it "compares current immutable refs instead of the historical PR file list" do
      allow(client).to receive(:pull_request_ref_oids).with("owner/repo", 42, named_base: true)
        .and_return(base: "current-base", head: "current-head")
      expect(client).to receive(:detailed_compare_evidence).with(
        "owner/repo", "current-base", "current-head", max_files: 100
      ).and_return(files: [ { filename: "only-feature.rb" } ], merge_base_sha: "merge-base")

      expect(client.detailed_pull_request_files("owner/repo", 42, base_sha: "current-base", head_sha: "current-head"))
        .to eq([ { filename: "only-feature.rb" } ])
    end

    # @spec REVIEW-VERIFY-007
    it "refuses a moved head before using comparison evidence" do
      allow(client).to receive(:pull_request_ref_oids).and_return(base: "current-base", head: "new-head")
      expect(client).not_to receive(:detailed_compare_files)

      expect { client.detailed_pull_request_files("owner/repo", 42, head_sha: "admitted-head") }
        .to raise_error(GithubClient::IncompleteComparisonError)
    end

    # @spec REVIEW-VERIFY-007
    it "refuses a moved base before using comparison evidence" do
      allow(client).to receive(:pull_request_ref_oids).and_return(base: "new-base", head: "current-head")
      expect(client).not_to receive(:detailed_compare_files)

      expect do
        client.detailed_pull_request_files("owner/repo", 42, base_sha: "admitted-base", head_sha: "current-head")
      end.to raise_error(GithubClient::ComparisonMovedError)
    end

    # @spec REVIEW-VERIFY-007
    it "refuses comparison evidence when the current base branch is unavailable" do
      allow(client).to receive(:pull_request_ref_oids).and_return(base: nil, head: "current-head")
      expect(client).not_to receive(:detailed_compare_files)

      expect { client.detailed_pull_request_files("owner/repo", 42, head_sha: "current-head") }
        .to raise_error(GithubClient::IncompleteComparisonError)
    end

    context "with a fork head commit" do
      let(:base_sha) { "a" * 40 }
      let(:fork_head) { "b" * 40 }
      let(:file_metadata) do
        { filename: "only-feature.rb", sha: "c" * 40, status: "modified",
          additions: 1, deletions: 1, changes: 2, patch: "@@ -1 +1\n-old\n+new" }
      end

      before do
        stub_request(:post, "#{api_base}/graphql")
          .with { |request| JSON.parse(request.body)["variables"] == { "owner" => "owner", "name" => "repo", "number" => 42 } }
          .to_return(status: 200,
            body: { data: { repository: { pullRequest: {
              baseRefOid: "d" * 40, headRefOid: fork_head, baseRef: { target: { oid: base_sha } }
            } } } }.to_json, headers: { "Content-Type" => "application/json" })
      end

      # @spec REVIEW-VERIFY-007
      it "retrieves the complete feature comparison in the base repository using the fork commit" do
        stub_request(:get, "#{api_base}/repos/owner/repo/compare/#{base_sha}...#{fork_head}")
          .to_return(status: 200, body: {
            merge_base_commit: { sha: "merge-base" }, files: [ file_metadata ]
          }.to_json,
            headers: { "Content-Type" => "application/json" })

        files = client.detailed_pull_request_files("owner/repo", 42, head_sha: fork_head)

        expect(files.size).to eq(1)
        expect(files.first).to include(filename: "only-feature.rb", patch: file_metadata[:patch])
      end

      # @spec REVIEW-VERIFY-007
      it "refuses a genuinely oversized feature comparison instead of truncating it" do
        files = 101.times.map { |index| file_metadata.merge(filename: "feature-#{index}.rb") }
        stub_request(:get, "#{api_base}/repos/owner/repo/compare/#{base_sha}...#{fork_head}")
          .to_return(status: 200, body: { files: files }.to_json,
            headers: { "Content-Type" => "application/json" })

        expect { client.detailed_pull_request_files("owner/repo", 42, head_sha: fork_head) }
          .to raise_error(GithubClient::IncompleteComparisonError)
      end
    end
  end

  describe "#pull_request_ref_oids" do
    let(:repo) { "owner/repo" }

    it "retains the recorded PR base identity for existing ref consumers" do # @spec FOCUSED-RUN-011
      stub_request(:post, "#{api_base}/graphql").to_return(
        status: 200,
        body: { data: { repository: { pullRequest: {
          baseRefOid: "recorded-base", headRefOid: "current-head",
          baseRef: { target: { oid: "named-base" } }
        } } } }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

      expect(client.pull_request_ref_oids("owner/repo", 42)).to eq(base: "recorded-base", head: "current-head")
    end


    # @spec FOCUSED-RUN-011
    it "uses the named base branch when GitHub retains a historical PR base" do
      stub_request(:post, "#{api_base}/graphql").to_return(
        status: 200,
        body: { data: { repository: { pullRequest: {
          baseRefOid: "historical-base", headRefOid: "current-head",
          baseRef: { target: { oid: "current-base" } }
        } } } }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

      expect(client.pull_request_ref_oids("owner/repo", 42, named_base: true)).to eq(base: "current-base", head: "current-head")
    end

    # @spec FOCUSED-RUN-011
    it "does not substitute a historical base when the named branch is unavailable" do
      stub_request(:post, "#{api_base}/graphql").to_return(
        status: 200,
        body: { data: { repository: { pullRequest: {
          baseRefOid: "historical-base", headRefOid: "current-head", baseRef: nil
        } } } }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

      expect(client.pull_request_ref_oids("owner/repo", 42, named_base: true)).to eq(base: nil, head: "current-head")
    end


    it "reads current base and head refs over uncached GraphQL" do
      request = stub_request(:post, "#{api_base}/graphql")
        .to_return(
          status: 200,
          body: {
            data: { repository: { pullRequest: {
              baseRefOid: "base-sha", headRefOid: "head-sha", baseRef: { target: { oid: "different-named-base" } }
            } } }
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      expect(client.pull_request_ref_oids(repo, 42)).to eq(base: "base-sha", head: "head-sha")
      expect(request).to have_been_requested.once
    end
  end

  describe "#pull_request_reviews", :no_db do
    let(:repo) { "owner/repo" }

    context "when reviews exist" do
      def stub_review_pages(repo:, number:, page_count:, remaining: nil)
        (1..page_count).each do |page|
          headers = { "Content-Type" => "application/json" }
          headers["X-RateLimit-Remaining"] = remaining.to_s if remaining
          if page < page_count
            headers["Link"] = "<#{api_base}/repos/#{repo}/pulls/#{number}/reviews?page=#{page + 1}>; rel=\"next\""
          end

          request = stub_request(:get, "#{api_base}/repos/#{repo}/pulls/#{number}/reviews")
          request = if page == 1
            request.with(query: hash_including("per_page" => "100"))
          else
            request.with(query: hash_including("page" => page.to_s))
          end
          request.to_return(
            status: 200,
            body: [ { id: page, user: { login: "reviewer#{page}" }, state: "COMMENTED" } ].to_json,
            headers: headers
          )
        end
      end

      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/pulls/42/reviews")
          .with(query: hash_including("per_page" => "100"))
          .to_return(
            status: 200,
            body: [
              {
                id: 1,
                user: { login: "reviewer" },
                state: "CHANGES_REQUESTED",
                submitted_at: "2026-02-20T10:00:00Z"
              },
              {
                id: 2,
                user: { login: "approver" },
                state: "APPROVED",
                submitted_at: "2026-02-21T10:00:00Z"
              }
            ].to_json,
            headers: {
              "Content-Type" => "application/json",
              "Link" => "<#{api_base}/repos/#{repo}/pulls/42/reviews?page=2>; rel=\"next\""
            }
          )

        stub_request(:get, "#{api_base}/repos/#{repo}/pulls/42/reviews")
          .with(query: hash_including("page" => "2"))
          .to_return(
            status: 200,
            body: [
              {
                id: 3,
                user: { login: "commenter" },
                state: "COMMENTED",
                submitted_at: "2026-02-22T10:00:00Z"
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns reviews from all pages with user, state, and submitted_at parsed as Time" do
        result = client.pull_request_reviews(repo, 42)

        expect(result.size).to eq(3)
        expect(result.first[:id]).to eq(1)
        expect(result.first[:user_login]).to eq("reviewer")
        expect(result.first[:state]).to eq("CHANGES_REQUESTED")
        expect(result.first[:submitted_at]).to be_a(Time)
        expect(result.first[:submitted_at]).to eq(Time.parse("2026-02-20T10:00:00Z"))
        expect(result.last[:state]).to eq("COMMENTED")
        expect(result.last[:user_login]).to eq("commenter")
      end

      it "temporarily enables auto_paginate and restores it" do
        expect(client.client.auto_paginate).to be false

        client.pull_request_reviews(repo, 42)

        expect(client.client.auto_paginate).to be false
      end

      # @spec PROMPT-ASSEMBLY-026
      it "refuses incomplete review pagination after an exhausted rate budget" do
        stub_review_pages(repo: repo, number: 44, page_count: 2, remaining: 0)

        expect { client.pull_request_reviews(repo, 44) }
          .to raise_error(GithubClient::IncompleteReviewsError)
        expect(a_request(:get, "#{api_base}/repos/#{repo}/pulls/44/reviews")
          .with(query: hash_including("page" => "2"))).not_to have_been_requested
      end

      # @spec PROMPT-ASSEMBLY-026
      it "accepts a complete review listing after an exhausted rate budget" do
        stub_review_pages(repo: repo, number: 44, page_count: 1, remaining: 0)

        expect(client.pull_request_reviews(repo, 44).map { |review| review[:id] }).to eq([ 1 ])
      end

      # @spec PROMPT-ASSEMBLY-026
      it "accepts a complete tenth review page without losing its latest state" do
        max_pages = GithubClient::PULL_REQUEST_REVIEWS_MAX_PAGES
        stub_review_pages(repo: repo, number: 43, page_count: max_pages)

        result = client.pull_request_reviews(repo, 43)

        expect(result.map { |review| review[:id] }).to eq((1..max_pages).to_a)
        expect(a_request(:get, "#{api_base}/repos/#{repo}/pulls/43/reviews")
          .with(query: hash_including("page" => max_pages.to_s))).to have_been_requested.once
        expect(a_request(:get, "#{api_base}/repos/#{repo}/pulls/43/reviews")
          .with(query: hash_including("page" => (max_pages + 1).to_s))).not_to have_been_requested
      end

      # @spec PROMPT-ASSEMBLY-026
      it "refuses incomplete review pagination without requesting page eleven" do
        max_pages = GithubClient::PULL_REQUEST_REVIEWS_MAX_PAGES
        stub_review_pages(repo: repo, number: 43, page_count: max_pages + 1)

        expect(Rails.logger).to receive(:warn).with(hash_including(
          message: "github_client.pull_request_reviews_pagination_truncated",
          max_pages: max_pages
        ))

        expect { client.pull_request_reviews(repo, 43) }
          .to raise_error(GithubClient::Error, /incomplete/)

        expect(a_request(:get, "#{api_base}/repos/#{repo}/pulls/43/reviews")
          .with(query: hash_including("page" => max_pages.to_s))).to have_been_requested.once
        expect(a_request(:get, "#{api_base}/repos/#{repo}/pulls/43/reviews")
          .with(query: hash_including("page" => (max_pages + 1).to_s))).not_to have_been_requested
      end

      # @spec PROMPT-ASSEMBLY-026
      it "does not report truncation when the configured final page has no successor" do
        max_pages = GithubClient::PULL_REQUEST_REVIEWS_MAX_PAGES
        stub_review_pages(repo: repo, number: 44, page_count: max_pages)

        expect(Rails.logger).not_to receive(:warn).with(hash_including(
          message: "github_client.pull_request_reviews_pagination_truncated"
        ))

        expect(client.pull_request_reviews(repo, 44).map { |review| review[:id] }).to eq((1..max_pages).to_a)
      end
    end

    context "when pull request does not exist" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/pulls/999/reviews")
          .with(query: hash_including("per_page" => "100"))
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect { client.pull_request_reviews(repo, 999) }.to raise_error(GithubClient::NotFoundError)
      end
    end
  end

  describe "#pull_request_files" do
    let(:repo) { "owner/repo" }

    context "when files exist" do
      before do
        stub_request(:get, %r{#{api_base}/repos/#{repo}/pulls/42/files})
          .to_return(
            status: 200,
            body: [
              { sha: "abc", filename: "app/models/user.rb", status: "modified" },
              { sha: "def", filename: "config/routes.rb", status: "added" }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns an array of file paths" do
        result = client.pull_request_files(repo, 42)

        expect(result).to eq(%w[app/models/user.rb config/routes.rb])
      end
    end

    context "when files span multiple pages" do
      before do
        stub_request(:get, %r{#{api_base}/repos/#{repo}/pulls/42/files})
          .with(query: hash_excluding("page" => "2"))
          .to_return(
            status: 200,
            body: [
              { sha: "abc", filename: "app/models/user.rb", status: "modified" }
            ].to_json,
            headers: {
              "Content-Type" => "application/json",
              "Link" => "<#{api_base}/repos/#{repo}/pulls/42/files?page=2>; rel=\"next\""
            }
          )

        stub_request(:get, %r{#{api_base}/repos/#{repo}/pulls/42/files})
          .with(query: hash_including("page" => "2"))
          .to_return(
            status: 200,
            body: [
              { sha: "def", filename: "config/routes.rb", status: "added" },
              { sha: "ghi", filename: "lib/tasks/cleanup.rake", status: "removed" }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns file paths from all pages" do
        result = client.pull_request_files(repo, 42)

        expect(result).to eq(%w[app/models/user.rb config/routes.rb lib/tasks/cleanup.rake])
      end
    end

    context "when pull request does not exist" do
      before do
        stub_request(:get, %r{#{api_base}/repos/#{repo}/pulls/999/files})
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect { client.pull_request_files(repo, 999) }.to raise_error(GithubClient::NotFoundError)
      end
    end
  end

  describe "#compare_summary" do
    let(:repo) { "owner/repo" }

    before do
      stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
        .to_return(
          status: 200,
          body: {
            ahead_by: 1,
            total_commits: 1,
            commits: [
              {
                sha: "head456",
                commit: { message: "fix: tighten provider validation" }
              }
            ],
            files: [
              {
                filename: "app/models/provider.rb",
                sha: "d5e2f1a9blobsha01",
                status: "modified",
                additions: 3,
                deletions: 1,
                changes: 4,
                patch: "@@ -1 +1\n-old\n+new",
                previous_filename: "app/models/legacy_provider.rb"
              }
            ]
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "returns commit and file metadata for summary generation" do
      result = client.compare_summary(repo, "base123", "head456")

      expect(result).to include(ahead_by: 1, total_commits: 1)
      expect(result[:commits]).to eq([
        { sha: "head456", message: "fix: tighten provider validation" }
      ])
      expect(result[:files]).to eq([
        {
          filename: "app/models/provider.rb",
          sha: "d5e2f1a9blobsha01",
          status: "modified",
          additions: 3,
          deletions: 1,
          changes: 4,
          patch: "@@ -1 +1\n-old\n+new",
          previous_filename: "app/models/legacy_provider.rb"
        }
      ])
    end
  end

  describe "#detailed_compare_files" do
    let(:repo) { "owner/repo" }

    before do
      stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
        .to_return(
          status: 200,
          body: {
            status: "ahead",
            merge_base_commit: { sha: "merge-base" },
            files: [
              { filename: "app/models/provider.rb", sha: "b" * 40, status: "modified",
                additions: 3, deletions: 1, changes: 4, patch: "@@ -1 +1\n-old\n+new" }
            ]
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end


    {
      filename: { filename: nil }, status: { status: nil }, blob: { sha: nil },
      counts: { additions: "3" }, rename: { status: "renamed", previous_filename: nil }
    }.each do |field, invalid|
      it "refuses malformed comparison file metadata for #{field}" do
        metadata = { filename: "app/models/provider.rb", status: "modified", sha: "b" * 40,
          additions: 3, deletions: 1, changes: 4, patch: "+fixed" }.merge(invalid)
        stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
          .to_return(status: 200, body: { files: [ metadata ] }.to_json,
            headers: { "Content-Type" => "application/json" })

        expect { client.detailed_compare_files(repo, "base123", "head456") }
          .to raise_error(GithubClient::IncompleteComparisonError)
      end
    end

    it "refuses malformed comparison file metadata for a non-object entry" do
      stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
        .to_return(status: 200, body: { files: [ nil ] }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect { client.detailed_compare_files(repo, "base123", "head456") }
        .to raise_error(GithubClient::IncompleteComparisonError)
    end

    [ [ 101, 100 ], [ 300, 500 ] ].each do |file_count, limit|
      it "refuses incomplete comparison evidence at #{file_count} files with limit #{limit}" do
        files = file_count.times.map { |index| { filename: "file_#{index}.rb", status: "modified", patch: "+fixed" } }
        stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
          .to_return(status: 200, body: { files: }.to_json, headers: { "Content-Type" => "application/json" })

        expect { client.detailed_compare_files(repo, "base123", "head456", max_files: limit) }
          .to raise_error(GithubClient::Error)
      end
    end


    it "returns detailed file metadata bound to the immutable commit range" do
      expect(client.detailed_compare_files(repo, "base123", "head456")).to eq([
        { filename: "app/models/provider.rb", previous_filename: "", sha: "b" * 40, status: "modified",
          additions: 3, deletions: 1, changes: 4, patch: "@@ -1 +1\n-old\n+new" }
      ])
    end

    it "returns the merge base with files from the same comparison read" do # @spec REVIEW-VERIFY-007
      expect(client.detailed_compare_evidence(repo, "base123", "head456")).to include(
        merge_base_sha: "merge-base",
        status: "ahead",
        files: [ hash_including(filename: "app/models/provider.rb") ]
      )
    end

    it "refuses evidence without a merge base" do # @spec REVIEW-VERIFY-007
      stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
        .to_return(status: 200, body: { files: [] }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect { client.detailed_compare_evidence(repo, "base123", "head456") }
        .to raise_error(GithubClient::IncompleteComparisonError)
    end

    it "preserves blob identity and rename provenance for the immutable commit range" do
      metadata = { filename: "app/models/provider.rb", previous_filename: "app/models/old_provider.rb",
        sha: "b" * 40, status: "renamed", additions: 3, deletions: 1, changes: 4, patch: "@@ -1 +1\n-old\n+new" }
      stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
        .to_return(status: 200, body: { files: [ metadata ] }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect(client.detailed_compare_files(repo, "base123", "head456")).to eq([ metadata ])
    end

    it "accepts complete binary-file metadata without a textual patch" do
      metadata = { filename: "image.png", sha: "b" * 40, status: "modified",
        additions: 0, deletions: 0, changes: 0 }
      stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
        .to_return(status: 200, body: { files: [ metadata ] }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect(client.detailed_compare_files(repo, "base123", "head456"))
        .to eq([ metadata.merge(previous_filename: "", patch: "") ])
    end

    %w[added removed modified renamed copied changed unchanged].each do |status|
      it "accepts declared comparison file status #{status}" do
        metadata = { filename: "file.rb", sha: "b" * 40, status:,
          additions: 1, deletions: 0, changes: 1, previous_filename: "original.rb", patch: "+fixed" }
        stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
          .to_return(status: 200, body: { files: [ metadata ] }.to_json,
            headers: { "Content-Type" => "application/json" })

        expect(client.detailed_compare_files(repo, "base123", "head456").sole[:status]).to eq(status)
      end
    end

    [ "unknown", "MODIFIED", " modified" ].each do |status|
      it "refuses undeclared comparison file status #{status.inspect}" do
        metadata = { filename: "file.rb", sha: "b" * 40, status:,
          additions: 1, deletions: 0, changes: 1, patch: "+fixed" }
        stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
          .to_return(status: 200, body: { files: [ metadata ] }.to_json,
            headers: { "Content-Type" => "application/json" })

        expect { client.detailed_compare_files(repo, "base123", "head456") }
          .to raise_error(GithubClient::IncompleteComparisonError)
      end
    end

    it "refuses to return a partial comparison at max_files" do
      stub_request(:get, "#{api_base}/repos/#{repo}/compare/base123...head456")
        .to_return(
          status: 200,
          body: {
            files: [
              { filename: "a.rb", status: "modified", additions: 1, deletions: 0, changes: 1, patch: "+a" },
              { filename: "b.rb", status: "modified", additions: 1, deletions: 0, changes: 1, patch: "+b" }
            ]
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      expect { client.detailed_compare_files(repo, "base123", "head456", max_files: 1) }
        .to raise_error(GithubClient::IncompleteComparisonError)
    end
  end

  describe "#tree_blobs" do # @spec AUTO-MERGE-013 AUTO-MERGE-015
    it "keeps file identities and submodule pointers while excluding directory entries" do
      stub_request(:get, "#{api_base}/repos/owner/repo/git/trees/head456")
        .with(query: { "recursive" => "true" })
        .to_return(status: 200, body: { tree: [
          { path: "app", sha: "directory-sha", type: "tree" },
          { path: "app/model.rb", sha: "blob-sha", mode: "100644", type: "blob" },
          { path: "vendor/component", sha: "submodule-sha", mode: "160000", type: "commit" }
        ] }.to_json, headers: { "Content-Type" => "application/json" })

      expect(client.tree_blobs("owner/repo", "head456")).to eq(
        "app/model.rb" => { sha: "blob-sha", mode: "100644" },
        "vendor/component" => { sha: "submodule-sha", mode: "160000" }
      )
    end
  end

  describe "#file_modes" do # @spec PROJECT-READINESS-008
    let(:repo) { "owner/repo" }

    def stub_tree(ref:, entries:)
      stub_request(:get, "#{api_base}/repos/#{repo}/git/trees/#{ref}")
        .with(query: { "recursive" => "true" })
        .to_return(status: 200, body: { tree: entries }.to_json,
          headers: { "Content-Type" => "application/json" })
    end

    it "returns the Git tree mode for a regular file entry" do
      stub_tree(ref: "head456", entries: [ { path: "bin/test", mode: "100755", type: "blob" } ])

      expect(client.file_modes(repo, paths: [ "bin/test" ], ref: "head456")).to eq("bin/test" => "100755")
    end

    it "returns symlink mode when Contents would dereference an in-repository target" do
      stub_tree(ref: "head456", entries: [ { path: "bin/test", mode: "120000", type: "blob" } ])

      expect(client.file_modes(repo, paths: [ "bin/test" ], ref: "head456")).to eq("bin/test" => "120000")
    end

    it "returns nil when the path is absent from the result tree" do
      stub_tree(ref: "head456", entries: [ { path: "bin/run.sh", mode: "100755", type: "blob" } ])

      expect(client.file_modes(repo, paths: [ "bin/test" ], ref: "head456")).to eq("bin/test" => nil)
    end

    it "resolves missing paths through non-recursive trees when the recursive tree is truncated" do
      stub_request(:get, "#{api_base}/repos/#{repo}/git/trees/head456")
        .with(query: { "recursive" => "true" })
        .to_return(status: 200, body: { tree: [], truncated: true }.to_json,
          headers: { "Content-Type" => "application/json" })
      stub_request(:get, "#{api_base}/repos/#{repo}/git/trees/head456")
        .with(query: {})
        .to_return(status: 200, body: { tree: [ { path: "bin", mode: "040000", type: "tree", sha: "binsha" } ] }.to_json,
          headers: { "Content-Type" => "application/json" })
      stub_request(:get, "#{api_base}/repos/#{repo}/git/trees/binsha")
        .with(query: {})
        .to_return(status: 200, body: { tree: [ { path: "test", mode: "100755", type: "blob" } ] }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect(client.file_modes(repo, paths: [ "bin/test" ], ref: "head456")).to eq("bin/test" => "100755")
    end
  end

  describe "#resolve_review_thread" do
    context "when resolution succeeds" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                resolveReviewThread: {
                  thread: { id: "thread_1", isResolved: true }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "resolves the thread" do
        result = client.resolve_review_thread("thread_1")

        expect(result.dig("data", "resolveReviewThread", "thread", "isResolved")).to be true
      end
    end
  end

  describe "#resolve_review_threads_batch" do
    context "when all threads resolve successfully" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                resolve_0: { thread: { id: "thread_1", isResolved: true } },
                resolve_1: { thread: { id: "thread_2", isResolved: true } }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns all threads as resolved" do
        result = client.resolve_review_threads_batch(%w[thread_1 thread_2])

        expect(result[:resolved]).to eq(%w[thread_1 thread_2])
        expect(result[:failed]).to be_empty
      end
    end

    context "when some threads fail" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                resolve_0: { thread: { id: "thread_1", isResolved: true } },
                resolve_1: nil
              },
              errors: [
                { message: "Thread not found", path: [ "resolve_1" ] }
              ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "reports partial success" do
        result = client.resolve_review_threads_batch(%w[thread_1 thread_2])

        expect(result[:resolved]).to eq(%w[thread_1])
        expect(result[:failed].size).to eq(1)
        expect(result[:failed].first[:id]).to eq("thread_2")
        expect(result[:failed].first[:error]).to include("Thread not found")
      end
    end

    context "when thread resolution is not confirmed" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                resolve_0: { thread: { id: "thread_1", isResolved: true } },
                resolve_1: { thread: { id: "thread_2", isResolved: false } }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "reports unconfirmed threads as failed" do
        result = client.resolve_review_threads_batch(%w[thread_1 thread_2])

        expect(result[:resolved]).to eq(%w[thread_1])
        expect(result[:failed].size).to eq(1)
        expect(result[:failed].first[:id]).to eq("thread_2")
        expect(result[:failed].first[:error]).to eq("Thread not confirmed as resolved")
      end
    end

    context "when called with empty list" do
      it "returns empty results without making API calls" do
        result = client.resolve_review_threads_batch([])

        expect(result).to eq(resolved: [], failed: [])
      end
    end
  end

  describe "#remove_labels_from_issue" do
    let(:repo) { "owner/repo" }
    let(:issue_number) { 1 }

    before do
      stub_request(:delete, "#{api_base}/repos/#{repo}/issues/#{issue_number}/labels/bug")
        .to_return(status: 200, body: [].to_json, headers: { "Content-Type" => "application/json" })
      stub_request(:delete, "#{api_base}/repos/#{repo}/issues/#{issue_number}/labels/wontfix")
        .to_return(status: 200, body: [].to_json, headers: { "Content-Type" => "application/json" })
    end

    it "removes all specified labels" do
      result = client.remove_labels_from_issue(repo, issue_number, %w[bug wontfix])

      expect(result[:removed]).to eq(%w[bug wontfix])
      expect(result[:failed]).to be_empty
    end

    context "when some labels fail" do
      before do
        stub_request(:delete, "#{api_base}/repos/#{repo}/issues/#{issue_number}/labels/missing")
          .to_return(status: 404, body: { message: "Not Found" }.to_json, headers: { "Content-Type" => "application/json" })
      end

      it "continues past failures and reports them" do
        result = client.remove_labels_from_issue(repo, issue_number, %w[bug missing wontfix])

        expect(result[:removed]).to eq(%w[bug wontfix])
        expect(result[:failed].size).to eq(1)
        expect(result[:failed].first[:label]).to eq("missing")
      end
    end
  end

  describe "#create_pull_request_comment_reply" do
    let(:repo) { "owner/repo" }

    context "when reply succeeds" do
      before do
        stub_request(:post, "#{api_base}/repos/#{repo}/pulls/42/comments")
          .with(body: { body: "Fixed!", in_reply_to: 100 }.to_json)
          .to_return(
            status: 201,
            body: { id: 200, body: "Fixed!", user: { login: "bot" } }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "creates a reply" do
        result = client.create_pull_request_comment_reply(repo, 42, 100, "Fixed!")

        expect(result.body).to eq("Fixed!")
      end
    end
  end

  describe "comment suppression" do
    let(:quiet_client) { GithubClient::CommentSuppressing.new(client) }

    it "does not post issue comments" do
      # @spec QUIET-MODE-002
      quiet_client.add_comment("owner/repo", 42, "Quietly recorded")

      expect(a_request(:post, "#{api_base}/repos/owner/repo/issues/42/comments")).not_to have_been_made
    end

    it "does not reply to pull request comments" do
      # @spec QUIET-MODE-002
      quiet_client.create_pull_request_comment_reply("owner/repo", 42, 100, "Quietly recorded")

      expect(a_request(:post, "#{api_base}/repos/owner/repo/pulls/42/comments")).not_to have_been_made
    end

    it "does not update issue or pull request comments" do
      # @spec QUIET-MODE-002
      quiet_client.update_comment("owner/repo", 100, "Quietly recorded")

      expect(a_request(:patch, "#{api_base}/repos/owner/repo/issues/comments/100")).not_to have_been_made
    end

    it "continues to update PR descriptions" do
      # @spec QUIET-MODE-002
      stub_request(:patch, "#{api_base}/repos/owner/repo/pulls/42")
        .with(body: { body: "Updated description" }.to_json)
        .to_return(status: 200, body: { number: 42, body: "Updated description" }.to_json)

      quiet_client.update_pull_request("owner/repo", 42, body: "Updated description")

      expect(a_request(:patch, "#{api_base}/repos/owner/repo/pulls/42")).to have_been_made.once
    end
  end

  describe "#dismiss_pull_request_review", :no_db do
    let(:repo) { "owner/repo" }
    let(:dismiss_url) { "#{api_base}/repos/#{repo}/pulls/42/reviews/100/dismissals" }
    let(:message) { "Subsequent review found no remaining actionable issues." }

    before do
      stub_request(:put, dismiss_url)
        .with(body: { message: message }.to_json)
        .to_return(
          status: 200,
          body: { id: 100, state: "DISMISSED" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "sends the dismissal message in the request body" do
      result = client.dismiss_pull_request_review(repo, 42, 100, message: message)

      expect(result.state).to eq("DISMISSED")
      expect(a_request(:put, dismiss_url).with(body: { message: message }.to_json)).to have_been_made.once
    end
  end

  describe "#request_bot_review" do
    let(:repo) { "owner/repo" }
    let(:pr_node_id) { "PR_kwDOTest123" }
    let(:bot_node_id) { "BOT_NODE_ID_TEST_123" }

    context "when request succeeds" do
      let!(:graphql_stub) do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: { pullRequest: { id: pr_node_id } }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          ).then
          .to_return(
            status: 200,
            body: {
              data: {
                requestReviews: { pullRequest: { id: pr_node_id } }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "sends the correct bot node IDs via GraphQL" do
        result = client.request_bot_review(repo, 42, bot_node_ids: [ bot_node_id ])

        expect(result.dig("data", "requestReviews", "pullRequest", "id")).to eq(pr_node_id)
        expect(graphql_stub).to have_been_requested.twice
      end

      it "includes botIds in the mutation variables" do
        client.request_bot_review(repo, 42, bot_node_ids: [ bot_node_id ])

        expect(
          a_request(:post, "#{api_base}/graphql")
            .with { |req|
              body = JSON.parse(req.body)
              body["query"].include?("requestReviews") &&
                body["variables"]["botIds"] == [ bot_node_id ] &&
                body["variables"]["pullRequestId"] == pr_node_id
            }
        ).to have_been_made.once
      end
    end

    context "when PR is not found" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: { repository: { pullRequest: nil } }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises NotFoundError" do
        expect {
          client.request_bot_review(repo, 999, bot_node_ids: [ bot_node_id ])
        }.to raise_error(GithubClient::NotFoundError, /999/)
      end
    end

    context "when GraphQL returns errors" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: { pullRequest: { id: pr_node_id } }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          ).then
          .to_return(
            status: 200,
            body: {
              errors: [ { message: "Copilot not available for this repository" } ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises ApiError with status 422 for unprocessable messages" do
        expect {
          client.request_bot_review(repo, 42, bot_node_ids: [ bot_node_id ])
        }.to raise_error(GithubClient::ApiError) { |e|
          expect(e.status).to eq(422)
          expect(e.message).to include("not available")
        }
      end
    end

    context "when GraphQL returns a generic error" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: { pullRequest: { id: pr_node_id } }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          ).then
          .to_return(
            status: 200,
            body: {
              errors: [ { message: "Something went wrong" } ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises ApiError with nil status" do
        expect {
          client.request_bot_review(repo, 42, bot_node_ids: [ bot_node_id ])
        }.to raise_error(GithubClient::ApiError) { |e|
          expect(e.status).to be_nil
        }
      end
    end

    # @spec GITHUB-SYNC-017
    context "when the App cannot request a bot review" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: { pullRequest: { id: pr_node_id } }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          ).then
          .to_return(
            status: 200,
            body: {
              errors: [ { message: "Resource not accessible by integration", type: "FORBIDDEN" } ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises a permission-shaped error so the PAT wrapper retries the mutation" do
        expect {
          client.request_bot_review(repo, 42, bot_node_ids: [ bot_node_id ])
        }.to raise_error(GithubClient::ApiError) { |error|
          expect(error.status).to eq(403)
          expect(error.message).to include("Resource not accessible by integration")
        }
      end
    end

    context "when GraphQL returns errors during node ID lookup" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              errors: [ { message: "Resource not accessible by integration" } ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises ApiError instead of NotFoundError" do
        expect {
          client.request_bot_review(repo, 42, bot_node_ids: [ bot_node_id ])
        }.to raise_error(GithubClient::ApiError, /not accessible/)
      end
    end
  end

  describe "REST retry middleware" do
    let(:repo) { "owner/repo" }

    it "retries on 503 and succeeds" do
      stub_request(:get, "#{api_base}/repos/#{repo}")
        .to_return(
          { status: 503, body: "Service Unavailable" },
          { status: 200, body: { full_name: repo }.to_json, headers: { "Content-Type" => "application/json" } }
        )

      result = client.repository(repo)
      expect(result.full_name).to eq(repo)
      expect(a_request(:get, "#{api_base}/repos/#{repo}")).to have_been_made.twice
      expect(http_retry_delays).to contain_exactly(a_value_between(0.5, 0.75))
    end

    it "retries on 502 and succeeds" do
      stub_request(:get, "#{api_base}/repos/#{repo}")
        .to_return(
          { status: 502, body: "Bad Gateway" },
          { status: 200, body: { full_name: repo }.to_json, headers: { "Content-Type" => "application/json" } }
        )

      result = client.repository(repo)
      expect(result.full_name).to eq(repo)
      expect(a_request(:get, "#{api_base}/repos/#{repo}")).to have_been_made.twice
      expect(http_retry_delays).to contain_exactly(a_value_between(0.5, 0.75))
    end

    # @spec TEST-SUITE-016
    it "honors Retry-After without waiting in the test process" do
      request = stub_request(:get, "#{api_base}/repos/#{repo}").to_return(
        { status: 503, headers: { "Retry-After" => "7" } },
        { status: 200, body: { full_name: repo }.to_json, headers: { "Content-Type" => "application/json" } }
      )

      expect(client.repository(repo).full_name).to eq(repo)
      expect(request).to have_been_requested.twice
      expect(http_retry_delays).to eq([ 7.0 ])
    end
  end

  describe "GraphQL retry middleware" do
    let(:repo) { "owner/repo" }

    it "retries on 503 and succeeds" do
      stub_request(:post, "#{api_base}/graphql")
        .to_return(
          { status: 503, body: "Service Unavailable" },
          {
            status: 200,
            body: {
              data: {
                repository: {
                  pullRequest: {
                    reviewThreads: { nodes: [] }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          }
        )

      result = client.review_threads(repo, 1)
      expect(result).to eq([])
      expect(a_request(:post, "#{api_base}/graphql")).to have_been_made.twice
    end

    it "retries on 429 and succeeds" do
      stub_request(:post, "#{api_base}/graphql")
        .to_return(
          { status: 429, body: "Rate limited" },
          {
            status: 200,
            body: {
              data: {
                repository: {
                  pullRequest: {
                    reviewThreads: { nodes: [] }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          }
        )

      result = client.review_threads(repo, 1)
      expect(result).to eq([])
      expect(a_request(:post, "#{api_base}/graphql")).to have_been_made.twice
    end

    it "raises after exhausting retries" do
      request = stub_request(:post, "#{api_base}/graphql")
        .to_return(status: 502, body: "Bad Gateway")

      expect { client.review_threads(repo, 1) }.to raise_error(GithubClient::ApiError)
      expect(request).to have_been_requested.times(4)
      expect(http_retry_delays.size).to eq(3)
      http_retry_delays.zip([ 0.5, 1.0, 2.0 ]).each do |delay, base|
        expect(delay).to be_between(base, base + 0.25)
      end
    end

    it "does not retry mutations" do
      stub = stub_request(:post, "#{api_base}/graphql")
        .to_return(status: 503, body: "Service Unavailable")

      expect { client.resolve_review_thread("thread_id") }.to raise_error(GithubClient::ApiError)
      expect(stub).to have_been_requested.once
      expect(http_retry_delays).to be_empty
    end
  end

  describe "#rate_limit_remaining" do
    context "when rate limit info is available" do
      it "returns remaining requests" do
        rate_limit = instance_double(Octokit::RateLimit, remaining: 4999)
        allow(client.client).to receive(:rate_limit).and_return(rate_limit)

        expect(client.rate_limit_remaining).to eq(4999)
      end
    end

    context "when rate limit request fails" do
      it "returns 0" do
        allow(client.client).to receive(:rate_limit).and_raise(Octokit::Error)

        expect(client.rate_limit_remaining).to eq(0)
      end
    end
  end

  describe "#rate_limit_remaining!" do
    it "returns remaining requests" do
      rate_limit = instance_double(Octokit::RateLimit, remaining: 4999)
      allow(client.client).to receive(:rate_limit).and_return(rate_limit)

      expect(client.rate_limit_remaining!).to eq(4999)
    end

    it "raises on transport/auth failure instead of returning 0" do
      allow(client.client).to receive(:rate_limit).and_raise(Octokit::Unauthorized)

      expect { client.rate_limit_remaining! }.to raise_error(Octokit::Unauthorized)
    end
  end

  describe "#rate_limit_low?" do
    context "when remaining is below threshold" do
      it "returns true" do
        rate_limit = instance_double(Octokit::RateLimit, remaining: 5)
        allow(client.client).to receive(:rate_limit).and_return(rate_limit)

        expect(client.rate_limit_low?).to be true
      end
    end

    context "when remaining is above threshold" do
      it "returns false" do
        rate_limit = instance_double(Octokit::RateLimit, remaining: 100)
        allow(client.client).to receive(:rate_limit).and_return(rate_limit)

        expect(client.rate_limit_low?).to be false
      end
    end

    context "with custom threshold" do
      it "returns true when remaining is below custom threshold" do
        rate_limit = instance_double(Octokit::RateLimit, remaining: 50)
        allow(client.client).to receive(:rate_limit).and_return(rate_limit)

        expect(client.rate_limit_low?(threshold: 100)).to be true
      end

      it "returns false when remaining is above custom threshold" do
        rate_limit = instance_double(Octokit::RateLimit, remaining: 50)
        allow(client.client).to receive(:rate_limit).and_return(rate_limit)

        expect(client.rate_limit_low?(threshold: 25)).to be false
      end
    end
  end

  describe "rate limit error handling" do
    let(:repo) { "owner/repo" }
    let(:reset_time) { Time.now.to_i + 3600 }
    let(:health_endpoint) { GithubHealthState.endpoint_for_github_token(42) }

    before do
      stub_request(:get, "#{api_base}/repos/#{repo}")
        .to_return(
          status: 403,
          body: { message: "API rate limit exceeded" }.to_json,
          headers: { "X-RateLimit-Reset" => reset_time.to_s }
        )

      stub_request(:get, "#{api_base}/rate_limit")
        .to_return(
          status: 200,
          body: {
            resources: {
              core: { limit: 5000, remaining: 0, reset: reset_time }
            },
            rate: { limit: 5000, remaining: 0, reset: reset_time }
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "raises RateLimitError with reset time" do
      expect { client.repository(repo) }.to raise_error(GithubClient::RateLimitError) do |error|
        expect(error.reset_at).not_to be_nil
      end
    end

    it "marks the GitHub health state as rate limited so dispatching pauses" do
      reset_at = 30.minutes.from_now
      allow(client.client).to receive(:rate_limit)
        .and_return(instance_double(Octokit::RateLimit, resets_at: reset_at, remaining: 0, limit: 5000))

      expect { client.repository(repo) }.to raise_error(GithubClient::RateLimitError)

      state = GithubHealthState.find_by(endpoint: health_endpoint)
      expect(state).to be_present
      expect(state.rate_limited_until).to be_within(1.second).of(reset_at)
      expect(state).to be_rate_limited
      expect(state.rate_limit_remaining).to eq(0)
      expect(state.rate_limit_limit).to eq(5000)
      expect(GithubHealthState.github_available?(endpoint: health_endpoint)).to be false
    end

    it "still raises RateLimitError when persisting the rate-limit state fails" do
      allow(GithubHealthState).to receive(:current).with(endpoint: health_endpoint)
        .and_raise(ActiveRecord::StatementInvalid.new("boom"))

      expect { client.repository(repo) }.to raise_error(GithubClient::RateLimitError)
    end

    it "does not clear a different credential's rate-limit state on success" do
      create(:github_health_state,
        endpoint: GithubHealthState.endpoint_for_github_token(7),
        rate_limited_until: 1.hour.from_now)

      stub_request(:get, "#{api_base}/repos/other/repo")
        .to_return(status: 200, body: { full_name: "other/repo" }.to_json, headers: { "Content-Type" => "application/json" })

      expect {
        described_class.new(
          token: "ghp_other_token_123456789012345678901234567890",
          health_endpoint: GithubHealthState.endpoint_for_github_token(8)
        ).repository("other/repo")
      }.not_to change {
        GithubHealthState.find_by(endpoint: GithubHealthState.endpoint_for_github_token(7))&.rate_limited_until
      }
    end
  end

  describe "generic API error handling" do
    let(:repo) { "owner/repo" }

    before do
      stub_request(:get, "#{api_base}/repos/#{repo}")
        .to_return(
          status: 403,
          body: { message: "Repository access blocked" }.to_json
        )

      stub_request(:get, "#{api_base}/rate_limit")
        .to_return(
          status: 200,
          body: {
            resources: { core: { limit: 5000, remaining: 4999, reset: Time.now.to_i } },
            rate: { limit: 5000, remaining: 4999, reset: Time.now.to_i }
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "raises ApiError with status code" do
      expect { client.repository(repo) }.to raise_error(GithubClient::ApiError) do |error|
        expect(error.status).to eq(403)
      end
    end
  end

  describe "#code_scanning_alerts" do
    let(:repo) { "owner/repo" }

    context "when alerts exist" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
          .with(query: hash_including("state" => "open"))
          .to_return(
            status: 200,
            body: [
              {
                number: 1667,
                state: "open",
                html_url: "https://github.com/owner/repo/security/code-scanning/1667",
                created_at: "2026-03-29T10:00:00Z",
                updated_at: "2026-03-29T12:00:00Z",
                rule: {
                  id: "py/sensitive-get-query",
                  description: "Sensitive data read from GET request",
                  security_severity_level: "high"
                },
                tool: { name: "CodeQL" },
                most_recent_instance: {
                  message: { text: "Reading sensitive data from a GET request." }
                }
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts/1667/instances")
          .with(query: { "per_page" => "100" })
          .to_return(
            status: 200,
            body: [
              {
                ref: "refs/heads/main", commit_sha: "a" * 40,
                analysis_key: "dynamic/codeql", category: "/language:ruby",
                analysis_created_at: "2026-03-29T09:00:00Z",
                message: { text: "Reading sensitive data from a GET request." },
                location: { path: "app/controllers/runners_controller.rb", start_line: 69,
                            end_line: 69, start_column: 36, end_column: 42 }
              }
            ].to_json,
            headers: { "Content-Type" => "application/json" }
          )
        stub_request(:get, "#{api_base}/repos/#{repo}/contents/app/controllers/runners_controller.rb")
          .with(query: { "ref" => "a" * 40 })
          .to_return(status: 200, body: { content: Base64.strict_encode64("one\ntwo\nthree\nfour\n") }.to_json,
            headers: { "Content-Type" => "application/json" })
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/analyses")
          .with(query: { "ref" => "refs/heads/main", "per_page" => "100" })
          .to_return(status: 200, body: [ { analysis_key: "dynamic/codeql", commit_sha: "a" * 40,
                                             created_at: "2026-03-29T09:00:00Z" } ].to_json,
            headers: { "Content-Type" => "application/json" })
      end

      it "returns parsed alert data" do
        result = client.code_scanning_alerts(repo, default_branch: "main")

        expect(result.size).to eq(1)
        alert = result.first
        expect(alert[:number]).to eq(1667)
        expect(alert[:state]).to eq("open")
        expect(alert[:severity]).to eq("high")
        expect(alert[:rule_id]).to eq("py/sensitive-get-query")
        expect(alert[:rule_description]).to eq("Sensitive data read from GET request")
        expect(alert[:tool_name]).to eq("CodeQL")
        expect(alert[:summary]).to eq("Reading sensitive data from a GET request.")
      end

      it "preserves branch-selected location and analysis identity" do
        # @spec GITHUB-SYNC-015
        alert = client.code_scanning_alerts(repo, default_branch: "main").first

        expect(alert[:location]).to include(path: "app/controllers/runners_controller.rb", start_line: 69)
        expect(alert[:ref]).to eq("refs/heads/main")
        expect(alert[:commit_sha]).to eq("a" * 40)
        expect(alert[:analysis_key]).to eq("dynamic/codeql")
      end

      it "returns timestamps as Time objects" do
        alert = client.code_scanning_alerts(repo, default_branch: "main").first

        expect(alert[:created_at]).to be_a(Time)
        expect(alert[:created_at].iso8601).to eq("2026-03-29T10:00:00Z")
        expect(alert[:updated_at]).to be_a(Time)
      end
    end

    it "marks multiple target-branch configurations as ambiguous" do
      # @spec GITHUB-SYNC-015
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
        .with(query: { "state" => "open", "per_page" => "100" })
        .to_return(status: 200, body: [ { number: 5, state: "open", rule: {}, tool: {} } ].to_json,
          headers: { "Content-Type" => "application/json" })
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts/5/instances")
        .with(query: { "per_page" => "100" })
        .to_return(status: 200, body: [ { ref: "refs/heads/main" }, { ref: "refs/heads/main" } ].to_json,
          headers: { "Content-Type" => "application/json" })

      alert = client.code_scanning_alerts(repo, default_branch: "main").first

      expect(alert[:location_context_status]).to eq("target_branch_instance_ambiguous")
      expect(alert[:location]).to be_nil
      expect(alert[:summary]).to be_nil
    end

    it "does not fall back to another branch's message when the target branch has no instance" do
      # @spec GITHUB-SYNC-015
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
        .with(query: { "state" => "open", "per_page" => "100" })
        .to_return(status: 200, body: [ { number: 5, state: "open", rule: {}, tool: {},
                                           most_recent_instance: { message: { text: "From feature branch" } } } ].to_json,
          headers: { "Content-Type" => "application/json" })
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts/5/instances")
        .with(query: { "per_page" => "100" })
        .to_return(status: 200, body: [ { ref: "refs/heads/feature",
                                           message: { text: "From feature branch" } } ].to_json,
          headers: { "Content-Type" => "application/json" })

      alert = client.code_scanning_alerts(repo, default_branch: "main").first

      expect(alert[:location_context_status]).to eq("target_branch_instance_missing")
      expect(alert[:summary]).to be_nil
    end

    context "with multiple alerts on the same target ref" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
          .with(query: { "state" => "open", "per_page" => "100" })
          .to_return(status: 200,
            body: [ { number: 5, state: "open", rule: {}, tool: {} },
                    { number: 6, state: "open", rule: {}, tool: {} } ].to_json,
            headers: { "Content-Type" => "application/json" })
      end

      def stub_target_branch_instance(alert_number)
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts/#{alert_number}/instances")
          .with(query: { "per_page" => "100" })
          .to_return(status: 200,
            body: [ { ref: "refs/heads/main", analysis_key: "dynamic/codeql", commit_sha: "a" * 40,
                      analysis_created_at: "2026-03-29T09:00:00Z",
                      location: { path: "app/controllers/runners_controller.rb", start_line: 69,
                                  end_line: 69, start_column: 36, end_column: 42 } } ].to_json,
            headers: { "Content-Type" => "application/json" })
        stub_request(:get, "#{api_base}/repos/#{repo}/contents/app/controllers/runners_controller.rb")
          .with(query: { "ref" => "a" * 40 })
          .to_return(status: 200, body: { content: Base64.strict_encode64("one\n") }.to_json,
            headers: { "Content-Type" => "application/json" })
      end

      def stub_analyses_for_ref
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/analyses")
          .with(query: { "ref" => "refs/heads/main", "per_page" => "100" })
          .to_return(status: 200, body: [ { analysis_key: "dynamic/codeql", commit_sha: "a" * 40,
                                            created_at: "2026-03-29T09:00:00Z" } ].to_json,
            headers: { "Content-Type" => "application/json" })
      end

      it "fetches analyses once per ref across alerts sharing that ref" do
        stub_target_branch_instance(5)
        stub_target_branch_instance(6)
        analyses_stub = stub_analyses_for_ref

        alerts = client.code_scanning_alerts(repo, default_branch: "main")

        expect(alerts.map { |alert| alert[:scan_time]&.iso8601 }).to all(eq("2026-03-29T09:00:00Z"))
        expect(analyses_stub).to have_been_requested.once
      end

      it "preserves an instance-fetch failure for remediation admission" do
        # @spec GITHUB-SYNC-019
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts/5/instances")
          .with(query: { "per_page" => "100" })
          .to_return(status: 500, body: { message: "Server Error" }.to_json)
        stub_target_branch_instance(6)
        stub_analyses_for_ref

        expect {
          client.code_scanning_alerts(repo, default_branch: "main")
        }.to raise_error(GithubClient::ApiError, /instances/)
      end
    end

    context "when code scanning is not enabled" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
          .with(query: hash_including("state" => "open"))
          .to_return(status: 404, body: { message: "Not Found" }.to_json)
      end

      it "raises NotFoundError" do
        expect { client.code_scanning_alerts(repo) }.to raise_error(GithubClient::NotFoundError)
      end
    end

    context "when no alerts exist" do
      before do
        stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
          .with(query: hash_including("state" => "open"))
          .to_return(
            status: 200,
            body: [].to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns an empty array" do
        result = client.code_scanning_alerts(repo)

        expect(result).to eq([])
      end
    end
  end

  describe "#code_scanning_available?" do
    let(:repo) { "owner/repo" }

    it "probes the alerts endpoint without fetching alert context" do # @spec GITHUB-SYNC-020
      alerts_request = stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
        .with(query: { "per_page" => "1" })
        .to_return(status: 200, body: [].to_json, headers: { "Content-Type" => "application/json" })

      expect(client.code_scanning_available?(repo)).to be(true)
      expect(alerts_request).to have_been_requested.once
    end
  end

  describe "#code_scanning_alert_dispositions" do
    let(:repo) { "owner/repo" }

    it "returns terminal alert dispositions without fetching per-alert context" do # @spec GITHUB-SYNC-019
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
        .with(query: { "state" => "dismissed", "per_page" => "100" })
        .to_return(
          status: 200,
          body: [ {
            number: 1667, state: "dismissed", dismissed_reason: "false positive",
            html_url: "https://github.com/owner/repo/security/code-scanning/1667",
            created_at: "2026-03-29T10:00:00Z", updated_at: "2026-03-29T12:00:00Z"
          } ].to_json,
          headers: { "Content-Type" => "application/json" }
        )

      alerts = client.code_scanning_alert_dispositions(repo, state: "dismissed")

      expect(alerts).to contain_exactly(
        hash_including(number: 1667, state: "dismissed", dismissed_reason: "false positive")
      )
      expect(a_request(:get, %r{/code-scanning/alerts/1667/instances})).not_to have_been_requested
    end
  end

  describe "#code_scanning_alert" do
    let(:repo) { "owner/repo" }

    before do
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts/1667")
        .to_return(
          status: 200,
          body: {
            number: 1667,
            state: "open",
            html_url: "https://github.com/owner/repo/security/code-scanning/1667",
            created_at: "2026-03-29T10:00:00Z",
            updated_at: "2026-03-29T12:00:00Z",
            rule: {
              id: "py/sensitive-get-query",
              description: "Sensitive data read from GET request",
              security_severity_level: "high"
            },
            tool: { name: "CodeQL" },
            most_recent_instance: {
              message: { text: "Reading sensitive data from a GET request." }
            }
          }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts/1667/instances")
        .with(query: { "per_page" => "100" })
        .to_return(
          status: 200,
          body: [
            {
              ref: "refs/heads/main", commit_sha: "a" * 40,
              analysis_key: "dynamic/codeql", category: "/language:ruby",
              analysis_created_at: "2026-03-29T09:00:00Z",
              message: { text: "Reading sensitive data from a GET request." },
              location: { path: "app/controllers/runners_controller.rb", start_line: 69,
                          end_line: 69, start_column: 36, end_column: 42 }
            }
          ].to_json,
          headers: { "Content-Type" => "application/json" }
        )
      stub_request(:get, "#{api_base}/repos/#{repo}/contents/app/controllers/runners_controller.rb")
        .with(query: { "ref" => "a" * 40 })
        .to_return(status: 200, body: { content: Base64.strict_encode64("one\ntwo\nthree\nfour\n") }.to_json,
          headers: { "Content-Type" => "application/json" })
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/analyses")
        .with(query: { "ref" => "refs/heads/main", "per_page" => "100" })
        .to_return(status: 200, body: [ { analysis_key: "dynamic/codeql", commit_sha: "a" * 40,
                                          created_at: "2026-03-29T09:00:00Z" } ].to_json,
          headers: { "Content-Type" => "application/json" })
    end

    it "returns the target-branch-enriched payload for the requested alert" do
      # @spec GITHUB-SYNC-015
      alert = client.code_scanning_alert(repo, 1667, default_branch: "main")

      expect(alert[:number]).to eq(1667)
      expect(alert[:location]).to include(path: "app/controllers/runners_controller.rb", start_line: 69)
      expect(alert[:ref]).to eq("refs/heads/main")
      expect(alert[:commit_sha]).to eq("a" * 40)
      expect(alert[:scan_time]&.iso8601).to eq("2026-03-29T09:00:00Z")
      expect(alert[:location_context_status]).to eq("available")
    end

    it "costs a fixed number of requests without listing sibling alerts" do
      client.code_scanning_alert(repo, 1667, default_branch: "main")

      expect(a_request(:get, "#{api_base}/repos/#{repo}/code-scanning/alerts")
        .with(query: hash_including("state"))).not_to have_been_made
    end
  end

  describe "#code_scanning_analyses" do
    let(:repo) { "owner/repo" }
    let(:commit_sha) { "a1" + "b" * 38 }
    let(:analysis_url) { "https://api.github.com/repos/octocat/hello-world/code-scanning/analyses/1842809913" }

    # Sanitized shape of a real list-analyses response (live observation
    # 2026-10-06, matching GitHub's documented schema): required error and
    # warning strings, identity fields, tool object, and no status field.
    let(:documented_analysis) do
      { ref: "refs/heads/main", commit_sha: commit_sha,
        analysis_key: ".github/workflows/codeql.yml:analyze", environment: %({"language":"ruby"}),
        error: "", category: "/language:ruby", created_at: "2026-10-06T09:00:00Z",
        results_count: 7, rules_count: 92, id: 1_842_809_913, url: analysis_url,
        sarif_id: "6c81cd8e-b078-4ac3-a3be-1dad7dbd0b53",
        tool: { name: "CodeQL", version: "2.21.0", guid: nil }, deletable: true, warning: "" }
    end

    def stub_analyses(payload)
      stub_request(:get, "#{api_base}/repos/#{repo}/code-scanning/analyses")
        .with(query: { "per_page" => "100" })
        .to_return(status: 200, body: payload.to_json, headers: { "Content-Type" => "application/json" })
    end

    it "normalizes a documented success that carries no status field" do
      # @spec EAGER-QUEUE-013
      stub_analyses([ documented_analysis ])

      expect(client.code_scanning_analyses(repo)).to contain_exactly(
        hash_including(
          id: "1842809913", status: "succeeded", ref: "main", commit_sha: commit_sha,
          tool_name: "CodeQL", category: "/language:ruby", error: "", warning: "",
          results_count: 7
        )
      )
    end

    it "classifies error-bearing analyses as failed and retains the error detail" do
      # @spec EAGER-QUEUE-013
      stub_analyses([ documented_analysis.merge(error: "processing timed out after 30m0s", results_count: 0) ])

      analysis = client.code_scanning_analyses(repo).first

      expect(analysis[:status]).to eq("failed")
      expect(analysis[:error]).to eq("processing timed out after 30m0s")
    end

    it "classifies analyses missing documented fields as malformed instead of trusting them" do
      # @spec EAGER-QUEUE-013
      stub_analyses([
        documented_analysis.except(:error, :ref, :commit_sha),
        documented_analysis.merge(error: nil)
      ])

      statuses = client.code_scanning_analyses(repo).map { |analysis| analysis[:status] }

      expect(statuses).to all(eq("malformed"))
    end

    it "classifies analyses missing tool.name or category as malformed so nil configuration cannot falsely match" do
      # @spec EAGER-QUEUE-013
      stub_analyses([
        documented_analysis.merge(tool: {}),
        documented_analysis.merge(tool: { name: nil }),
        documented_analysis.merge(category: nil),
        documented_analysis.merge(category: "")
      ])

      statuses = client.code_scanning_analyses(repo).map { |analysis| analysis[:status] }

      expect(statuses).to all(eq("malformed"))
    end

    it "classifies analyses with a missing or null warning as malformed instead of trusting them" do
      # @spec EAGER-QUEUE-013
      stub_analyses([
        documented_analysis.except(:warning),
        documented_analysis.merge(warning: nil)
      ])

      statuses = client.code_scanning_analyses(repo).map { |analysis| analysis[:status] }

      expect(statuses).to all(eq("malformed"))
    end
  end

  describe "#review_comment_reactions_batch" do
    let(:repo) { "owner/repo" }

    context "when reactions exist" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  pullRequest: {
                    threads: {
                      pageInfo: { hasNextPage: false },
                      nodes: [
                        {
                          comments: {
                            pageInfo: { hasNextPage: false },
                            nodes: [
                              {
                                databaseId: 101,
                                reactions: {
                                  pageInfo: { hasNextPage: false },
                                  nodes: [
                                    { user: { login: "alice" }, content: "THUMBS_UP", createdAt: "2024-01-01T00:00:00Z" }
                                  ]
                                }
                              }
                            ]
                          }
                        }
                      ]
                    }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns reactions from all review comments" do
        result = client.review_comment_reactions_batch(repo, 1)

        expect(result.size).to eq(1)
        expect(result.first[:user_login]).to eq("alice")
        expect(result.first[:content]).to eq("+1")
      end
    end

    context "when GraphQL returns errors" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              errors: [ { message: "rate limited" } ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises ApiError instead of returning empty results" do
        expect { client.review_comment_reactions_batch(repo, 1) }
          .to raise_error(GithubClient::ApiError, /rate limited/)
      end
    end

    context "when a comment has more than 100 reactions (paginated)" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  pullRequest: {
                    threads: {
                      pageInfo: { hasNextPage: false },
                      nodes: [
                        {
                          comments: {
                            pageInfo: { hasNextPage: false },
                            nodes: [
                              {
                                databaseId: 202,
                                reactions: {
                                  pageInfo: { hasNextPage: true },
                                  nodes: Array.new(100) { |i|
                                    { user: { login: "user#{i}" }, content: "THUMBS_UP", createdAt: "2024-01-01T00:00:00Z" }
                                  }
                                }
                              }
                            ]
                          }
                        }
                      ]
                    }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )

        stub_request(:get, "#{api_base}/repos/owner/repo/pulls/comments/202/reactions")
          .to_return(
            status: 200,
            body: Array.new(105) { |i|
              { user: { login: "user#{i}" }, content: "+1", created_at: "2024-01-01T00:00:00Z" }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "falls back to REST API for the overflowing comment" do
        result = client.review_comment_reactions_batch(repo, 1)

        expect(result.size).to eq(105)
        expect(WebMock).to have_requested(:get, "#{api_base}/repos/owner/repo/pulls/comments/202/reactions")
      end
    end

    context "when review threads are truncated" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  pullRequest: {
                    threads: {
                      pageInfo: { hasNextPage: true },
                      nodes: [
                        {
                          comments: {
                            pageInfo: { hasNextPage: true },
                            nodes: [
                              {
                                databaseId: 401,
                                reactions: {
                                  pageInfo: { hasNextPage: false },
                                  nodes: [
                                    { user: { login: "alice" }, content: "THUMBS_UP", createdAt: "2024-01-01T00:00:00Z" }
                                  ]
                                }
                              }
                            ]
                          }
                        }
                      ]
                    }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "logs warnings for truncated threads and comments" do
        expect(Rails.logger).to receive(:warn).with(hash_including(
          message: "github_client.review_threads_truncated"
        ))
        expect(Rails.logger).to receive(:warn).with(hash_including(
          message: "github_client.review_thread_comments_truncated"
        ))

        result = client.review_comment_reactions_batch(repo, 1)
        expect(result.size).to eq(1)
      end
    end

    context "when REST fallback fails for one comment but others succeed" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  pullRequest: {
                    threads: {
                      pageInfo: { hasNextPage: false },
                      nodes: [
                        {
                          comments: {
                            pageInfo: { hasNextPage: false },
                            nodes: [
                              {
                                databaseId: 301,
                                reactions: {
                                  pageInfo: { hasNextPage: true },
                                  nodes: []
                                }
                              },
                              {
                                databaseId: 302,
                                reactions: {
                                  pageInfo: { hasNextPage: false },
                                  nodes: [
                                    { user: { login: "bob" }, content: "THUMBS_UP", createdAt: "2024-01-01T00:00:00Z" }
                                  ]
                                }
                              }
                            ]
                          }
                        }
                      ]
                    }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )

        stub_request(:get, "#{api_base}/repos/owner/repo/pulls/comments/301/reactions")
          .to_return(status: 500, body: "Internal Server Error")
      end

      it "returns reactions from successful comments and skips the failed one" do
        result = client.review_comment_reactions_batch(repo, 1)

        expect(result.size).to eq(1)
        expect(result.first[:user_login]).to eq("bob")
      end
    end
  end

  describe "#issue_comments_batch" do
    let(:repo) { "owner/repo" }

    context "when comments exist" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  issue_10: {
                    comments: {
                      pageInfo: { hasPreviousPage: false },
                      nodes: [
                        { author: { login: "alice" }, body: "first", createdAt: "2024-01-01T00:00:00Z",
                          url: "https://github.com/acme/repo/issues/10#issuecomment-1" },
                        { author: { login: "bob" }, body: "second", createdAt: "2024-01-02T00:00:00Z" }
                      ]
                    }
                  },
                  issue_20: {
                    comments: {
                      pageInfo: { hasPreviousPage: false },
                      nodes: []
                    }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns a hash mapping issue numbers to sorted comments" do
        result = client.issue_comments_batch(repo, [ 10, 20 ])

        expect(result.keys).to contain_exactly(10, 20)
        expect(result[10].size).to eq(2)
        expect(result[10].first.body).to eq("first")
        expect(result[10].first.html_url).to eq("https://github.com/acme/repo/issues/10#issuecomment-1")
        expect(result[10].last.body).to eq("second")
        expect(result[20]).to eq([])
      end
    end

    context "when an issue does not exist" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  issue_99: nil
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "returns empty array for missing issues" do
        result = client.issue_comments_batch(repo, [ 99 ])

        expect(result[99]).to eq([])
      end
    end

    context "when comments are truncated" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  issue_10: {
                    comments: {
                      pageInfo: { hasPreviousPage: true },
                      nodes: [
                        { author: { login: "alice" }, body: "recent", createdAt: "2024-01-02T00:00:00Z" }
                      ]
                    }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "logs a truncation warning" do
        allow(Rails.logger).to receive(:warn)

        client.issue_comments_batch(repo, [ 10 ])

        expect(Rails.logger).to have_received(:warn).with(
          hash_including(
            message: "github_client.issue_comments_truncated",
            repo: repo,
            issue_number: 10
          )
        )
      end
    end

    context "when GraphQL returns errors" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              errors: [ { message: "something went wrong" } ]
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "raises ApiError" do
        expect { client.issue_comments_batch(repo, [ 10 ]) }
          .to raise_error(GithubClient::ApiError, /something went wrong/)
      end
    end

    context "with empty issue numbers" do
      it "returns empty hash without making a request" do
        result = client.issue_comments_batch(repo, [])

        expect(result).to eq({})
      end
    end

    context "with string issue numbers" do
      before do
        stub_request(:post, "#{api_base}/graphql")
          .to_return(
            status: 200,
            body: {
              data: {
                repository: {
                  issue_10: {
                    comments: {
                      pageInfo: { hasPreviousPage: false },
                      nodes: []
                    }
                  }
                }
              }
            }.to_json,
            headers: { "Content-Type" => "application/json" }
          )
      end

      it "coerces string numbers to integers" do
        result = client.issue_comments_batch(repo, [ "10" ])

        expect(result.keys).to contain_exactly(10)
      end
    end
  end

  describe "GitHub health state integration" do
    it "records a failure on server errors" do
      stub_request(:get, "#{api_base}/user")
        .to_return(status: 500,
          body: { message: "Internal Server Error" }.to_json,
          headers: { "Content-Type" => "application/json" })

      state = create(:github_health_state)

      expect { client.validate_token }.to raise_error(GithubClient::ApiError)
      expect(state.reload.failure_count).to be >= 1
    end

    it "records a success on successful calls" do
      stub_request(:get, "#{api_base}/user")
        .to_return(
          status: 200,
          body: { login: "testuser", id: 1, name: "Test", email: "t@t.com" }.to_json,
          headers: { "Content-Type" => "application/json", "X-OAuth-Scopes" => "repo" }
        )

      state = create(:github_health_state, failure_count: 3)

      client.validate_token

      expect(state.reload.failure_count).to eq(0)
    end

    it "does not record a failure on 404 errors" do
      stub_request(:get, "#{api_base}/repos/owner/repo")
        .to_return(status: 404, body: { message: "Not Found" }.to_json, headers: { "Content-Type" => "application/json" })

      state = create(:github_health_state)

      expect { client.repository("owner/repo") }.to raise_error(GithubClient::NotFoundError)
      expect(state.reload.failure_count).to eq(0)
    end
  end

  describe "token refresh on 401 (handle_errors)" do
    let(:fresh_token) { "ghp_fresh_token_9999999999999999999999" }
    let(:refresher) { -> { fresh_token } }
    let(:client) do
      described_class.new(token: token, health_endpoint: health_endpoint, token_refresher: refresher)
    end

    it "refreshes and retries once on 401, then succeeds" do
      stub_request(:get, "#{api_base}/user")
        .to_return(status: 401, body: { message: "Bad credentials" }.to_json)
        .to_return(
          status: 200,
          body: { login: "testuser", id: 1, name: "Test", email: "t@t.com" }.to_json,
          headers: { "Content-Type" => "application/json", "X-OAuth-Scopes" => "repo" }
        )

      result = client.validate_token
      expect(result[:login]).to eq("testuser")
    end

    it "does not retry more than once on repeated 401" do
      stub_request(:get, "#{api_base}/user")
        .to_return(status: 401, body: { message: "Bad credentials" }.to_json)

      expect { client.validate_token }.to raise_error(GithubClient::AuthenticationError)
    end

    it "raises AuthenticationError without a refresher" do
      no_refresher_client = described_class.new(token: token, health_endpoint: health_endpoint)
      stub_request(:get, "#{api_base}/user")
        .to_return(status: 401, body: { message: "Bad credentials" }.to_json)

      expect { no_refresher_client.validate_token }.to raise_error(GithubClient::AuthenticationError)
    end

    it "does not loop infinitely when refresher returns a blank token" do
      blank_refresher_client = described_class.new(
        token: token, health_endpoint: health_endpoint, token_refresher: -> { "" }
      )
      stub_request(:get, "#{api_base}/user")
        .to_return(status: 401, body: { message: "Bad credentials" }.to_json)

      expect { blank_refresher_client.validate_token }.to raise_error(GithubClient::AuthenticationError)
    end
  end

  describe "token refresh on 401 (graphql_request)" do
    let(:fresh_token) { "ghp_fresh_token_9999999999999999999999" }
    let(:refresher) { -> { fresh_token } }
    let(:client) do
      described_class.new(token: token, health_endpoint: health_endpoint, token_refresher: refresher)
    end

    it "refreshes and retries once on GraphQL 401, then succeeds" do
      stub_request(:post, "#{api_base}/graphql")
        .to_return(status: 401, body: '{"message":"Bad credentials"}')
        .to_return(
          status: 200,
          body: { data: { viewer: { login: "testuser" } } }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      data = client.send(:graphql_request, "query { viewer { login } }")
      expect(data.dig("data", "viewer", "login")).to eq("testuser")
    end

    it "does not retry more than once on repeated GraphQL 401" do
      stub_request(:post, "#{api_base}/graphql")
        .to_return(status: 401, body: '{"message":"Bad credentials"}')

      expect {
        client.send(:graphql_request, "query { viewer { login } }")
      }.to raise_error(GithubClient::AuthenticationError)
    end
  end

  describe "#refresh_token!" do
    let(:fresh_token) { "ghp_fresh_token_9999999999999999999999" }

    it "clears the cached token digest so the HTTP cache namespace changes" do
      refresher = -> { fresh_token }
      test_client = described_class.new(token: token, health_endpoint: health_endpoint, token_refresher: refresher)

      old_digest = test_client.send(:cache_token_digest)
      test_client.send(:refresh_token!)
      new_digest = test_client.send(:cache_token_digest)

      expect(new_digest).not_to eq(old_digest)
      expect(new_digest).to eq(Digest::SHA256.hexdigest(fresh_token))
    end

    it "preserves constructor options in the refreshed Octokit client" do
      refresher = -> { fresh_token }
      test_client = described_class.new(
        token: token,
        health_endpoint: health_endpoint,
        token_refresher: refresher,
        api_endpoint: "https://gh.example.com/api/v3"
      )

      test_client.send(:refresh_token!)

      expect(test_client.client.access_token).to eq(fresh_token)
      expect(test_client.client.api_endpoint).to eq("https://gh.example.com/api/v3/")
    end

    it "preserves delegated error translation after a token refresh" do
      refresher = -> { fresh_token }
      test_client = described_class.new(token: token, health_endpoint: health_endpoint, token_refresher: refresher)

      test_client.send(:refresh_token!)

      allow(test_client.client.__getobj__).to receive(:repository)
        .with("owner/repo")
        .and_raise(Octokit::NotFound.new(status: 404, body: { message: "Not Found" }.to_json))

      expect { test_client.repository("owner/repo") }.to raise_error(GithubClient::NotFoundError)
    end

    it "retries delegated pass-through methods with the refreshed token after a 401" do
      refresher = -> { fresh_token }
      test_client = described_class.new(token: token, health_endpoint: health_endpoint, token_refresher: refresher)

      stub_request(:get, "#{api_base}/repos/owner/repo")
        .with(headers: { "Authorization" => "token #{token}" })
        .to_return(
          status: 401,
          body: { message: "Bad credentials" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
      stub_request(:get, "#{api_base}/repos/owner/repo")
        .with(headers: { "Authorization" => "token #{fresh_token}" })
        .to_return(
          status: 200,
          body: { id: 1, full_name: "owner/repo" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      repository = test_client.repository("owner/repo")

      expect(repository.full_name).to eq("owner/repo")
    end
  end
end
