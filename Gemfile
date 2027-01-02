# frozen_string_literal: true

source "https://rubygems.org"

# Bundle edge Rails instead: gem "rails", github: "rails/rails", branch: "main"
gem "rails", "~> 8.1.4"
# The modern asset pipeline for Rails [https://github.com/rails/propshaft]
gem "propshaft"
# Use postgresql as the database for Active Record
gem "pg", "~> 1.7"
# Use the Puma web server [https://github.com/puma/puma]
gem "puma", ">= 5.0"
# Bundle and transpile JavaScript [https://github.com/rails/jsbundling-rails]
gem "jsbundling-rails"
# Hotwire's SPA-like page accelerator [https://turbo.hotwired.dev]
gem "turbo-rails"
# Hotwire's modest JavaScript framework [https://stimulus.hotwired.dev]
gem "stimulus-rails"
# Bundle and process CSS [https://github.com/rails/cssbundling-rails]
gem "cssbundling-rails"
gem "chartkick"
# Exception reporting (RDR-039)
gem "exception_notification", "~> 5.0"

# Use Active Model has_secure_password [https://guides.rubyonrails.org/active_model_basics.html#securepassword]
# gem "bcrypt", "~> 3.1.7"

# Authentication [https://github.com/heartcombo/devise]
gem "devise"

# Authorization [https://github.com/varvet/pundit]
gem "pundit"
# 4.5.11 fixes GHSA-5fr9-w856-2r7h.
gem "avo", "~> 4.5", ">= 4.5.11"

# Temporal requires JSON < 3. Retain JSON 2.x until the worker SDK supports 3.x.
gem "json", "~> 2.0"

# Docker API's transitive MultiJson dependency is selected by Sawyer/Octokit.
# 1.21.2 forwards parser options as keywords, as required by json 3.x.
gem "multi_json", ">= 1.21.2"

# RDoc is pulled in by irb, but releases before 8.2.0 ship servers that other
# sites can read (GHSA-f2h7-gh53-jh39) and that traverse paths on Windows
# (GHSA-r7hm-9qmr-qfh4). Pin the fixed line so a transitive resolution
# cannot reintroduce a vulnerable release.
gem "rdoc", ">= 8.2.0", require: false

# Bootsnap's transitive MessagePack dependency. 1.8.8 fixes the JRuby
# decoder and packer advisories (GHSA-2h8x-wf8h-5gp6, GHSA-9jqc-mfr7-47f3,
# GHSA-vqmj-5m9p-qq9h). Pin the fixed line so a transitive resolution
# cannot reintroduce a vulnerable release.
gem "msgpack", ">= 1.8.8", require: false

# Soft-delete for low-volume reference records
gem "discard"

# CSV parsing (bundled gem since Ruby 3.4)
gem "csv"

# GitHub API client [https://github.com/octokit/octokit.rb]
gem "octokit"

# Read bounded hosted CI artifacts without extracting repository files.
# 3.9.0 fixes entry size validation (GHSA-fmhr-2h97-2qjq).
gem "rubyzip", "~> 3.9", require: false

gem "faraday-retry"
gem "faraday-http-cache"

# Temporal workflow orchestration [https://temporal.io]
# Defer loading — 139 MB gem with native Rust extensions only needed for
# Temporal client/worker code, not the web process boot path.
# Switch to a released native gem once it releases the Ruby GVL around
# record_activity_heartbeat and retains safe custom-slot permit cleanup.
gem "temporalio", "~> 1.12.0", group: :temporal, require: false,
  git: "https://github.com/viamin/sdk-ruby.git",
  branch: "paid/heartbeat-gvl-source-build",
  ref: "a49ec2218474991a94ee2bb3cd47194d2bbf98b1", glob: "temporalio/*.gemspec", submodules: true, force_ruby_platform: true
gem "opentelemetry-sdk", require: false
gem "opentelemetry-exporter-otlp", require: false

# Docker API client [https://github.com/upserve/docker-api]
# Defer loading — only used by container management services.
gem "docker-api", require: false

# Qdrant vector database client [https://github.com/patterns-ai-core/qdrant-ruby]
# Defer loading — only used by knowledge/vector search services.
gem "qdrant-ruby", require: false

# AWS S3 client [https://github.com/aws/aws-sdk-ruby]
# Defer loading — only used by screenshot storage services.
gem "aws-sdk-s3", require: false

# Unified interface for AI agent CLIs [https://github.com/viamin/agent-harness]
# 0.33.0 ships the opencode-ai bump (>= 1.18.9) that recognizes the
# zai_coding / glm model family (fixes #3045, tracks viamin/agent-harness#316).
# 0.36.8 is the first release containing all three fixes for the 2026-08-24
# issue-analysis provider outage (fixes #3643, tracks viamin/agent-harness#365,
# #366, #367): OpenCode arm64 binary selection, Codex model-catalog parsing of
# the "max" reasoning level plus ChatGPT-auth model compatibility, and Claude
# "Not logged in" responses raising AuthenticationError.
# 0.44.22 includes viamin/agent-harness#499 and #500: OpenAI Responses
# protocol support for reasoning models with function tools, plus allowlisted
# actionable provider diagnostics (fixes #4546).
# 0.44.36 routes isolated Codex API-key text requests over HTTPS
# (viamin/agent-harness#537; fixes #5091).
# 0.44.40 preserves OpenCode provider configuration maps (#5205,
# viamin/agent-harness#548). 0.46.1 adds managed Codex refresh exchange
# metadata (viamin/agent-harness#559) and the OpenRouter privacy routing
# correction (#560). 0.46.3 contains the bare-caller-watchdog commit/deadline
# correction (viamin/agent-harness#563). 0.47.1 is the first release shipping
# the merged harness failure fixes and OpenCode unattended sandbox permissions
# (viamin/agent-harness#590, #629) together with the OpenCode normalized
# usage telemetry of #634 (fixes #6450).
# Bundler locks the published release and its CLI contracts in Gemfile.lock.
gem "agent-harness"

# Runtime model registry for canonical model metadata, pricing, and capabilities.
# Lower bound keeps the GHSA-42r3-x6vx-x49x / CVE-2026-67991 ReDoS fix
# (Polynomial-Time ReDoS in Bedrock video output prefix normalization), which
# landed in 2.0.0.rc1 and carries forward through later releases. Upper bound
# tracks the latest minor line reviewed for compatibility; bump deliberately.
gem "ruby_llm", ">= 2.0.0.rc1", "< 2.3"

# Code analysis tool for VCS mining (churn/hotspot analysis) [https://github.com/viamin/ruby-maat]
# Defer loading — invoked as CLI binary, not via Ruby API.
gem "ruby-maat", require: false

# Catch unsafe migrations anywhere migrations can run. Phase-1 bridge
# migrations call `safety_assured`, so the gem cannot be limited to
# development/test only.
gem "strong_migrations"

# Runtime feature flags for staged rollouts
gem "flipper"
gem "flipper-active_record"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[windows jruby]

# Use the database-backed adapters for Rails.cache and Action Cable
gem "solid_cache"
# @spec RAILS-CONTROL-PLANE-009
# 4.1.0's batched writer deadlocks during development reload. Keep synchronous
# writes until a newer release passes spec/integration/action_cable/subscription_adapter/solid_cable_reload_spec.rb.
gem "solid_cable", "4.1.0"

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# Deploy this application anywhere as a Docker container [https://kamal-deploy.org]
gem "kamal", require: false

# Add HTTP asset caching/compression and X-Sendfile acceleration to Puma [https://github.com/basecamp/thruster/]
gem "thruster", require: false

group :development, :test do
  # See https://guides.rubyonrails.org/debugging_rails_applications.html#debugging-with-the-debug-gem
  # 1.11.2 fixes the remote debugger cookie checks (GHSA-7r39-x8rp-x2hf,
  # GHSA-wg5r-4h8f-3w25). Pin the fixed line so a resolution cannot
  # reintroduce a vulnerable release.
  gem "debug", ">= 1.11.2", platforms: %i[mri windows], require: "debug/prelude"

  # N+1 query detection for Rails requests and specs.
  gem "pg_query", require: false
  gem "prosopite"

  # Audits gems for known security defects (use config/bundler-audit.yml to ignore issues)
  gem "bundler-audit", require: false

  # Static analysis for security vulnerabilities [https://brakemanscanner.org/]
  gem "brakeman", require: false

  # Omakase Ruby styling [https://github.com/rails/rubocop-rails-omakase/]
  gem "rubocop-rails-omakase", require: false

  # Additional RuboCop extensions
  gem "rubocop-rspec", require: false

  # Performance suggestions for Ruby code [https://github.com/fasterer/fasterer]
  gem "fasterer", require: false

  # Testing framework
  gem "rspec-rails"
  gem "factory_bot_rails"
  gem "faker"
  gem "shoulda-matchers"
end

group :test do
  gem "crystalball", github: "viamin/crystalball", ref: "80f65d093b80c9e5d7b86826b2b0b27854bbfd32", require: false
  # Pact provider verification is intentionally held to the 1.x line: its
  # verifier CLI is the provider-side contract entry point until iOS pacts
  # are published to the broker.
  gem "pact-provider-verifier", "~> 1.39", require: false
  # Pact permits rack-proxy 0.x, but its pre-1.0 releases have a response
  # smuggling vulnerability. Keep provider verification on the fixed release.
  gem "rack-proxy", ">= 1.0.3", require: false
  # 1.3.2 and earlier have a stored XSS in the HTML report (GHSA-22cm-mw22-5p4v),
  # a workflow command injection through `--annotate github` output
  # (GHSA-4cj5-hmwx-r888), and a path traversal that lets resultset filenames
  # escape SimpleCov.root (GHSA-v34c-wjr3-v6v9). All are fixed in 1.3.3.
  gem "simplecov", ">= 1.3.3", require: false
  gem "capybara"
  gem "cuprite", "~> 1.0"
  gem "fixture_kit"
  # Mutation testing uses the MIT-licensed viamin/mutant fork by default.
  gem "mutant", github: "viamin/mutant", branch: "main", require: false
  gem "mutant-rspec", github: "viamin/mutant", branch: "main", require: false
  gem "rspec-github", "~> 3.0", require: false
  gem "test-prof"
  gem "webmock"
end

group :development do
  # Local PostgreSQL performance dashboard, mounted at /pghero in development.
  gem "pghero", "~> 4.1"

  # Use console on exceptions pages [https://github.com/rails/web-console]
  gem "web-console"

  # Request-level performance metrics dashboard [https://github.com/igorkasyanchuk/rails_performance]
  gem "rails_performance"

  # Per-request profiler overlay backed by vernier + prosopite [https://github.com/codergeek121/dial]
  gem "dial", "~> 0.6"

  # Developer tools for HTML+ERB templates [https://herb-tools.dev]
  gem "herb", require: false
end

gem "good_job", "~> 4.24"

# HealthController requires the Redis client even when development gems are excluded.
# @spec PROD-CONFIG-007
gem "redis", "~> 6.0"

# Pagination [https://github.com/ddnexus/pagy]
gem "pagy", "~> 43.8"

# PDF text extraction for knowledge imports.
gem "hexapdf", "~> 1.13"

# Search and filtering [https://github.com/activerecord-hackery/ransack]
gem "ransack"

# Database functions and triggers for schema.rb [https://github.com/teoljungberg/fx]
gem "fx"

# Model change tracking via PostgreSQL triggers [https://github.com/palkan/logidze]
gem "logidze"

gem "committee", "~> 5.7"
