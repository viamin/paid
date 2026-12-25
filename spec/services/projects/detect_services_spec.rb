# frozen_string_literal: true

require "rails_helper"
require "base64"
require "ostruct"

RSpec.describe Projects::DetectServices do
  let(:github_client) { instance_double(GithubClient) }

  # Use lightweight stubs for AR models to avoid DB connections during class loading
  let(:github_token_stub) { Struct.new(:client).new(github_client) }
  let(:project) { Struct.new(:owner, :repo, :github_token, :account_id).new("test-owner", "test-repo", github_token_stub, 1) }

  let(:service_container_class) do
    Class.new do
      def self.configured_services
        self
      end

      def self.where(**_kwargs)
        raise "stub me"
      end
    end
  end

  before do
    stub_const("ServiceContainer", service_container_class)
    # Default: all files return NotFound
    allow(github_client).to receive(:contents).and_raise(GithubClient::NotFoundError)
    # Default: no service containers exist in this account
    empty_scope = instance_double(ActiveRecord::Relation)
    allow(empty_scope).to receive_messages(where: double(index_by: {}), order: empty_scope)
    allow(empty_scope).to receive(:each)
    allow(service_container_class).to receive(:where).and_return(empty_scope)
  end

  def stub_file(path, content)
    encoded = Base64.encode64(content)
    response = OpenStruct.new(content: encoded)
    allow(github_client).to receive(:contents)
      .with("test-owner/test-repo", path: path)
      .and_return(response)
  end

  # Stubs account-scoped ServiceContainer queries for named containers.
  # Exact-name queries return all stubbed containers; the fallback scan
  # also iterates them (matching by image pattern when names differ).
  def stub_containers(*names)
    containers_by_name = names.each_with_object({}) do |name, hash|
      hash[name] = Struct.new(:name, :image).new(name, "#{name}:latest")
    end
    account_scope = instance_double(ActiveRecord::Relation)
    allow(account_scope).to receive_messages(where: double(index_by: containers_by_name), order: account_scope)
    allow(account_scope).to receive(:each) { |&block| containers_by_name.values.each(&block) }
    allow(service_container_class).to receive(:where).and_return(account_scope)
    containers_by_name
  end

  # Stubs account-scoped ServiceContainer queries where containers have custom
  # names but recognizable images (e.g. "My Postgres" => "postgres:16").
  # Exact-name queries find nothing; the fallback scan iterates all containers.
  def stub_containers_by_image(containers_spec)
    containers = containers_spec.map { |name, image| Struct.new(:name, :image).new(name, image) }
    account_scope = instance_double(ActiveRecord::Relation)
    allow(account_scope).to receive_messages(where: double(index_by: {}), order: account_scope)
    allow(account_scope).to receive(:each) { |&block| containers.each(&block) }
    allow(service_container_class).to receive(:where).and_return(account_scope)
    containers.index_by(&:name)
  end

  describe ".call" do
    context "when Gemfile contains pg and redis gems" do
      before do
        stub_file("Gemfile", <<~GEMFILE)
          source "https://rubygems.org"
          gem "rails"
          gem "pg"
          gem "redis"
          gem "sidekiq"
        GEMFILE
      end

      it "detects postgres and redis services" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres", "redis")
      end

      it "deduplicates redis from both redis gem and sidekiq" do
        result = described_class.call(project: project)

        service_names = result.detected.map { |d| d[:service] }
        expect(service_names.count("redis")).to eq(1)
      end

      it "reports the source as Gemfile" do
        result = described_class.call(project: project)

        postgres_detection = result.detected.find { |d| d[:service] == "postgres" }
        expect(postgres_detection[:source]).to eq("Gemfile")
      end

      context "when matching containers exist" do
        it "returns matched containers" do
          containers = stub_containers("postgres", "redis")
          result = described_class.call(project: project)

          expect(result.matched).to contain_exactly(containers["postgres"], containers["redis"])
        end

        it "returns no unmatched" do
          stub_containers("postgres", "redis")
          result = described_class.call(project: project)

          expect(result.unmatched).to be_empty
        end
      end

      context "when no matching containers exist" do
        it "returns unmatched detections" do
          result = described_class.call(project: project)

          expect(result.unmatched).to be_present
          unmatched_services = result.unmatched.map { |d| d[:service] }
          expect(unmatched_services).to include("postgres", "redis")
        end
      end
    end

    context "when a container exists with matching image but non-canonical name" do
      before do
        stub_file("Gemfile", <<~GEMFILE)
          gem "pg"
          gem "redis"
        GEMFILE
      end

      it "matches postgres by image pattern when no container is named 'postgres'" do
        stub_containers_by_image("Screenshot Postgres" => "postgres:16", "My Redis" => "redis:7-alpine")

        result = described_class.call(project: project)

        matched_names = result.matched.map(&:name)
        expect(matched_names).to include("Screenshot Postgres", "My Redis")
        expect(result.unmatched).to be_empty
      end

      it "prefers exact name match over image-pattern match" do
        containers = stub_containers("postgres")
        image_container = Struct.new(:name, :image).new("Other Postgres", "postgres:16")
        # Both containers must be visible in the fallback scan; exact-name lookup
        # still returns only the canonical "postgres" container.
        account_scope = instance_double(ActiveRecord::Relation)
        allow(account_scope).to receive_messages(where: double(index_by: { "postgres" => containers["postgres"] }), order: account_scope)
        allow(account_scope).to receive(:each) { |&block| [ containers["postgres"], image_container ].each(&block) }
        allow(service_container_class).to receive(:where).and_return(account_scope)

        result = described_class.call(project: project)

        matched_names = result.matched.map(&:name)
        expect(matched_names).to include("postgres")
        expect(matched_names).not_to include("Other Postgres")
      end

      it "reports unmatched when no container image matches" do
        stub_containers_by_image("My MySQL" => "mysql:8")

        result = described_class.call(project: project)

        unmatched_services = result.unmatched.map { |d| d[:service] }
        expect(unmatched_services).to include("postgres", "redis")
      end

      it "scopes container lookups to the project's own account" do
        scope = instance_double(ActiveRecord::Relation)
        allow(scope).to receive_messages(where: double(index_by: {}), order: scope)
        allow(scope).to receive(:each)
        expect(service_container_class).to receive(:where)
          .with(hash_including(account_id: project.account_id))
          .and_return(scope)

        described_class.call(project: project)
      end
    end

    context "when package.json contains database dependencies" do
      before do
        stub_file("package.json", <<~JSON)
          {
            "name": "my-app",
            "dependencies": {
              "express": "^4.18.0",
              "pg": "^8.11.0",
              "ioredis": "^5.3.0"
            },
            "devDependencies": {
              "@elastic/elasticsearch": "^8.0.0"
            }
          }
        JSON
      end

      it "detects postgres, redis, and elasticsearch" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres", "redis", "elasticsearch")
      end

      it "reports the source as package.json" do
        result = described_class.call(project: project)

        result.detected.each do |detection|
          expect(detection[:source]).to eq("package.json")
        end
      end
    end

    context "when docker-compose.yml declares services" do
      before do
        stub_file("docker-compose.yml", <<~YAML)
          version: "3.8"
          services:
            db:
              image: postgres:16
              ports:
                - "5432:5432"
            cache:
              image: redis:7-alpine
              ports:
                - "6379:6379"
            search:
              image: elasticsearch:8.11.0
        YAML
      end

      it "detects services from compose images" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres", "redis", "elasticsearch")
      end

      it "reports the source as docker-compose.yml" do
        result = described_class.call(project: project)

        result.detected.each do |detection|
          expect(detection[:source]).to eq("docker-compose.yml")
        end
      end
    end

    context "when compose.yml is used instead of docker-compose.yml" do
      before do
        stub_file("compose.yml", <<~YAML)
          services:
            postgres:
              image: postgres:16
        YAML
      end

      it "falls back to compose.yml and reports correct source" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres")

        detection = result.detected.find { |d| d[:service] == "postgres" }
        expect(detection[:source]).to eq("compose.yml")
      end
    end

    context "when config/database.yml specifies an adapter" do
      before do
        stub_file("config/database.yml", <<~YAML)
          default: &default
            adapter: postgresql
            encoding: unicode
            pool: 5

          development:
            <<: *default
            database: myapp_development

          test:
            <<: *default
            database: myapp_test
        YAML
      end

      it "detects postgres from the adapter" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres")
      end

      it "reports the source as config/database.yml" do
        result = described_class.call(project: project)

        db_detection = result.detected.find { |d| d[:source] == "config/database.yml" }
        expect(db_detection).to be_present
        expect(db_detection[:dependency]).to eq("postgresql")
      end
    end

    context "when config/database.yml contains ERB" do
      before do
        stub_file("config/database.yml", <<~YAML)
          default: &default
            adapter: postgresql
            encoding: unicode
            pool: <%= ENV.fetch("RAILS_MAX_THREADS") { 5 } %>
            url: <%= ENV["DATABASE_URL"] %>

          production:
            <<: *default
        YAML
      end

      it "handles ERB templates gracefully" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres")
      end
    end

    context "when config/database.yml uses multi-db nested structure" do
      before do
        stub_file("config/database.yml", <<~YAML)
          production:
            primary:
              adapter: postgresql
              database: myapp_production
            cache:
              adapter: postgresql
              database: myapp_cache
        YAML
      end

      it "detects postgres from nested adapter keys" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres")
      end
    end

    context "when multiple sources detect the same service" do
      before do
        stub_file("Gemfile", <<~GEMFILE)
          gem "pg"
        GEMFILE
        stub_file("config/database.yml", <<~YAML)
          default:
            adapter: postgresql
        YAML
      end

      it "deduplicates across sources" do
        result = described_class.call(project: project)

        postgres_detections = result.detected.select { |d| d[:service] == "postgres" }
        expect(postgres_detections.size).to eq(1)
      end
    end

    context "when docker-compose.yml exceeds size limit" do
      it "returns empty results" do
        oversized = "services:\n  db:\n    image: postgres:16\n" + ("x" * 65_000)
        stub_file("docker-compose.yml", oversized)

        result = described_class.call(project: project)
        compose_detections = result.detected.select { |d| d[:source] == "docker-compose.yml" }
        expect(compose_detections).to be_empty
      end
    end

    context "when no files are found" do
      it "returns empty results" do
        result = described_class.call(project: project)

        expect(result.detected).to be_empty
        expect(result.matched).to be_empty
        expect(result.unmatched).to be_empty
        expect(result.any_detected?).to be false
      end
    end

    context "when a non-NotFound GitHub API error occurs" do
      it "propagates the error instead of silently swallowing it" do
        allow(github_client).to receive(:contents)
          .with("test-owner/test-repo", path: "Gemfile")
          .and_raise(GithubClient::RateLimitError.new)

        expect { described_class.call(project: project) }.to raise_error(GithubClient::RateLimitError)
      end
    end

    context "when files contain invalid content" do
      it "handles invalid JSON gracefully" do
        stub_file("package.json", "not valid json {{{")

        result = described_class.call(project: project)
        expect(result.detected).to be_empty
      end

      it "handles invalid YAML gracefully" do
        stub_file("docker-compose.yml", "invalid: yaml: content: [}")

        result = described_class.call(project: project)
        expect(result.detected).to be_empty
      end

      it "handles invalid UTF-8 content gracefully" do
        # Simulate a file with invalid UTF-8 bytes
        invalid_utf8 = "gem \"pg\"\ngem \"\xFF\xFE\"".b
        encoded = Base64.encode64(invalid_utf8)
        response = OpenStruct.new(content: encoded)
        allow(github_client).to receive(:contents)
          .with("test-owner/test-repo", path: "Gemfile")
          .and_return(response)

        result = described_class.call(project: project)
        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres")
      end

      it "handles Psych errors during docker-compose.yml parsing" do
        # Psych.parse raises SyntaxError on truly malformed YAML (e.g., bare
        # tab characters). This exercises the Psych::Exception rescue clause.
        stub_file("docker-compose.yml", "services:\n\t- invalid")

        result = described_class.call(project: project)
        expect(result.detected).to be_empty
      end

      it "handles Psych errors during database.yml parsing" do
        stub_file("config/database.yml", "default:\n\t- invalid")

        result = described_class.call(project: project)
        expect(result.detected).to be_empty
      end
    end

    context "when config/database.yml contains multi-line ERB" do
      before do
        stub_file("config/database.yml", <<~YAML)
          default: &default
            adapter: postgresql
            pool: <%
              if ENV["RAILS_MAX_THREADS"]
                ENV["RAILS_MAX_THREADS"]
              else
                5
              end
            %>

          production:
            <<: *default
        YAML
      end

      it "handles multi-line ERB templates gracefully" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres")
      end
    end

    context "when docker-compose.yml uses YAML anchors" do
      before do
        stub_file("docker-compose.yml", <<~YAML)
          x-common: &common
            restart: always

          services:
            db:
              <<: *common
              image: postgres:16
            cache:
              <<: *common
              image: redis:7
        YAML
      end

      it "detects services from compose files with anchors" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres", "redis")
      end
    end

    context "when docker-compose.yml exceeds alias limit" do
      it "returns empty results to prevent YAML bomb expansion" do
        # Build a YAML payload with aliases exceeding MAX_YAML_ALIASES
        lines = [ "x-base: &base\n  restart: always\n" ]
        lines << "services:\n"
        110.times do |i|
          lines << "  svc#{i}:\n    <<: *base\n    image: postgres:16\n"
        end
        stub_file("docker-compose.yml", lines.join)

        result = described_class.call(project: project)
        compose_detections = result.detected.select { |d| d[:source] == "docker-compose.yml" }
        expect(compose_detections).to be_empty
      end
    end

    context "when docker-compose.yml uses service names without explicit images" do
      before do
        stub_file("docker-compose.yml", <<~YAML)
          services:
            postgres:
              environment:
                POSTGRES_PASSWORD: secret
            redis:
              command: redis-server
        YAML
      end

      it "detects services from service names" do
        result = described_class.call(project: project)

        services = result.detected.map { |d| d[:service] }
        expect(services).to include("postgres", "redis")
      end
    end
  end

  describe Projects::DetectServices::Result do
    describe "#notice_message" do
      it "reports added services" do
        result = described_class.new(
          detected: [ { service: "postgres", source: "Gemfile", dependency: "pg" } ],
          matched: [ double(name: "postgres") ],
          unmatched: []
        )
        expect(result.notice_message(%w[postgres])).to eq("Added postgres.")
      end

      it "reports unmatched services" do
        result = described_class.new(
          detected: [ { service: "elasticsearch", source: "Gemfile", dependency: "searchkick" } ],
          matched: [],
          unmatched: [ { service: "elasticsearch", source: "Gemfile" } ]
        )
        expect(result.notice_message([])).to include("elasticsearch detected but no matching service container exists")
      end

      it "reports already associated count" do
        result = described_class.new(
          detected: [ { service: "postgres", source: "Gemfile", dependency: "pg" } ],
          matched: [ double(name: "postgres") ],
          unmatched: []
        )
        expect(result.notice_message([])).to include("1 already associated")
      end

      it "returns fallback when no changes" do
        result = described_class.new(detected: [], matched: [], unmatched: [])
        expect(result.notice_message([])).to eq("All detected services are already associated.")
      end
    end
  end
end
