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
gem "avo", "4.5.11"

# Temporal SDK releases with safe native slot-permit cleanup require JSON 2.x.
gem "json", "~> 2.0"

# Docker API's transitive MultiJson dependency is selected by Sawyer/Octokit.
# 1.21.2 forwards parser options as keywords, as required by json 3.x.
gem "multi_json", ">= 1.21.2"

# Soft-delete for low-volume reference records
gem "discard"

# CSV parsing (bundled gem since Ruby 3.4)
gem "csv"

# GitHub API client [https://github.com/octokit/octokit.rb]
gem "octokit"

gem "faraday-retry"
gem "faraday-http-cache"

# Temporal workflow orchestration [https://temporal.io]
# Defer loading — 139 MB gem with native Rust extensions only needed for
# Temporal client/worker code, not the web process boot path.
# Remove the source pin after a release contains sdk-ruby#699.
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
# correction (viamin/agent-harness#563).
# Temporary CLI text corrections; remove after viamin/agent-harness#585
# and viamin/agent-harness#590 release. Includes merged Claude limit
# classification (#595), MiniMax/GLM diagnostics (#597/#601), and Codex/OpenCode
# stdin transport (#600/#608) without CLI pin changes.
# OpenCode unattended external-sandbox permissions: viamin/agent-harness#629.
# #590, #629, and the OpenCode normalized usage telemetry of #634 (fixes
# #6450) merged 2026-12-20/24 and first ship together in RubyGems release
# 0.47.1 (published 2026-12-24T22:40:06Z). 0.47.1 is still inside the 72h
# publish quarantine (TOOLCHAIN-PIN-050) as of this commit. Move this pin to
# 0.47.1 and drop the git/ref source via normal Bundler tooling once it
# clears quarantine (>= 2026-12-27T22:40 UTC); do not adopt 0.47.0 alone, it
# omits #590 and #629.
gem "agent-harness", "0.46.3", git: "https://github.com/viamin/agent-harness.git",
  ref: "4cd258ce647ea110f274a03a1c7198fab4bbd30b"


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
  gem "debug", platforms: %i[mri windows], require: "debug/prelude"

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
  gem "crystalball", github: "viamin/crystalball", ref: "7699367ffe5c5be3531e2c06cd49a01fcf7614a8", require: false
  # Pact provider verification is intentionally held to the 1.x line: its
  # verifier CLI is the provider-side contract entry point until iOS pacts
  # are published to the broker.
  gem "pact-provider-verifier", "~> 1.39", require: false
  # Pact permits rack-proxy 0.x, but its pre-1.0 releases have a response
  # smuggling vulnerability. Keep provider verification on the fixed release.
  gem "rack-proxy", ">= 1.0.3", require: false
  gem "simplecov", require: false
  gem "capybara"
  gem "ferrum", path: "vendor/ferrum"
  gem "cuprite"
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

# Pagination [https://github.com/ddnexus/pagy]
gem "pagy", "~> 43.8"

# PDF text extraction for knowledge imports. Versions before 2.17.0 allow
# crafted PDFs to exhaust parser resources.
gem "pdf-reader", ">= 2.17.0"

# Search and filtering [https://github.com/activerecord-hackery/ransack]
gem "ransack"

# Database functions and triggers for schema.rb [https://github.com/teoljungberg/fx]
gem "fx"

# Model change tracking via PostgreSQL triggers [https://github.com/palkan/logidze]
gem "logidze"

gem "committee", "~> 5.7"
