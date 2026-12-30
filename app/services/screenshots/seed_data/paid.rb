# frozen_string_literal: true

require "digest"

module Screenshots
  module SeedData
    class Paid
      POSTGRES_IMAGE = "postgres:16.15"
      # Frozen RDR-067 corpus committed in-repo; the labeling screenshot reads
      # it from disk, so the path must stay checked out with the app.
      SHADOW_EVALUATION_MANIFEST_PATH =
        "docs/intent/intent-conformance-rollout/shadow-evaluation-manifest-2026-10-13.yml"
      FACET_CONFIDENCE_MANIFEST_PATH =
        "docs/intent/facet-confidence/assessment-corpus-manifest-v1.yml"

      class << self
        def call
          password = "screenshot-password-123"

          account = Account.find_or_create_by!(slug: "screenshot-account") do |record|
            record.name = "Screenshot Account"
          end

          user = User.find_or_initialize_by(email: "screenshot@example.com")
          user.account = account
          user.password = password
          user.password_confirmation = password
          user.save!

          unless user.account_memberships.exists?(account: account)
            user.account_memberships.create!(account: account, role: :owner)
          end

          user.settings.update!(
            allowed_service_images: [ POSTGRES_IMAGE, "redis:7-alpine", "selenium/standalone-chromium:latest" ]
          )

          github_token = GithubToken.find_or_create_by!(account: account, name: "Screenshot Token") do |record|
            record.created_by = user
            record.token = "ghp_#{'a' * 36}"
            record.scopes = [ "repo" ]
            record.validation_status = "validated"
          end

          github_installation = GithubInstallation.find_or_create_by!(account: account, github_installation_id: 9_999_998) do |record|
            record.account_login = "paid"
            record.target_type = "Organization"
            record.repository_selection = "selected"
            record.accessible_repositories = [
              {
                "id" => 9_999_999,
                "full_name" => "paid/screenshots",
                "name" => "screenshots",
                "owner" => "paid",
                "default_branch" => "main",
                "private" => true
              }
            ]
          end

          project = Project.find_or_create_by!(account: account, github_id: 9_999_999) do |record|
            record.github_token = github_token
            record.created_by = user
            record.name = "Screenshot Project"
            record.owner = "paid"
            record.repo = "screenshots"
            record.default_branch = "main"
            record.poll_interval_seconds = 60
            record.label_mappings = {}
            record.allowed_github_usernames = [ user.email ]
          end

          # @spec UNIFIED-WORK-ITEMS-004
          tenant_setting = account.tenant_setting!
          tenant_setting.update!(features: tenant_setting.features.merge("unified_work_items" => true))

          work_item = account.work_items.find_or_create_by!(
            provider: "linear",
            resource_type: "issue",
            external_id: "screenshot-work-item"
          ) do |record|
            record.title = "Capture the unified work-item browser"
            record.last_synced_at = Time.current
          end

          WorkItemAssignment.find_or_create_by!(account: account, work_item: work_item, project: project) do |record|
            record.default_execution = true
          end

          installation_project = Project.find_or_create_by!(account: account, github_id: 9_999_998) do |record|
            record.github_installation = github_installation
            record.created_by = user
            record.name = "Screenshot Installation Project"
            record.owner = "paid"
            record.repo = "installation-screenshots"
            record.default_branch = "main"
            record.poll_interval_seconds = 60
            record.label_mappings = {}
            record.allowed_github_usernames = [ user.email ]
          end

          clarifying_issue = project.issues.find_or_create_by!(github_issue_id: 9_999_991) do |record|
            record.github_number = 1964
            record.title = "Answer issue clarifying questions via Paid UI wizard"
            record.body = <<~MARKDOWN
              <!-- paid:enhance-issue -->

              ## Clarifying questions
              1. What is the desired end-to-end behavior after the user submits answers?
              2. Should the wizard allow editing previous answers before submission?

              ## Current context
              - Waiting for a trusted collaborator to answer in the Paid UI.
            MARKDOWN
            record.github_creator_login = user.email
            record.github_state = "open"
            record.github_created_at = 1.day.ago
            record.github_updated_at = Time.current
            record.paid_state = "needs_input"
            record.labels = [ project.enhance_issue_needs_input_label_name ]
          end

          change_intent = project.change_intents.find_or_create_by!(title: "Draft change intent for screenshot coverage") do |record|
            record.issue = clarifying_issue
            record.intent = "Persist a confirmed directional intent so future agents reuse it instead of re-eliciting."
            record.behavior = "Given a reviewer approves a draft change intent, the record becomes active and joins the knowledge base."
            record.constraints = "Drafts stay draft until a human reviewer approves them; they never enter the knowledge pipeline on their own."
            record.decisions_made = "Rejected auto-activating drafts without human review to preserve intent provenance."
            record.status = "draft"
          end

          # Converges the digest on repeat runs so the seeded evaluation always
          # describes the manifest currently checked out.
          # @spec INTENT-CONFORMANCE-ROLLOUT-009
          shadow_evaluation = project.intent_conformance_shadow_evaluations
            .find_or_initialize_by(purpose: "rdr-067-measured-rollout")
          shadow_evaluation.assign_attributes(
            policy: "solo",
            status: "labeling",
            manifest_path: SHADOW_EVALUATION_MANIFEST_PATH,
            manifest_commit: "",
            manifest_digest: Digest::SHA256.file(Rails.root.join(SHADOW_EVALUATION_MANIFEST_PATH)).hexdigest,
            solo_maintainer: user,
            created_by: user
          )
          shadow_evaluation.save!

          # Seed the new and labeling screens from one stable evidence
          # generation so screenshot capture exercises both GET routes.
          # @spec FACET-CONFIDENCE-020
          facet_confidence_evaluation = project.facet_confidence_evaluations
            .find_or_initialize_by(issue: clarifying_issue, corpus_digest: Digest::SHA256.file(Rails.root.join(FACET_CONFIDENCE_MANIFEST_PATH)).hexdigest)
          facet_confidence_evaluation.assign_attributes(
            status: "labeling",
            corpus_path: FACET_CONFIDENCE_MANIFEST_PATH,
            corpus_version: "facet-confidence-corpus-v1",
            rubric_version: "facet-confidence-v1",
            model_version: "claude-sonnet-4-6",
            created_by: user
          )
          facet_confidence_evaluation.save!

          provider = user.runners.find_or_create_by!(runner_key: Runner.default_runner_key, auth_type: "subscription")
          provider.update!(enabled_for_agent_runs: true, enabled_for_fallback: true)

          service_container = ServiceContainer.find_or_create_by!(account: account, name: "Screenshot Postgres") do |record|
            record.image = POSTGRES_IMAGE
            record.port = 5432
            record.env = {}
            record.status = "stopped"
          end
          # Converge datasets seeded before a pin change: the create block above
          # only runs for new records, but the allowlist rewrite always applies.
          # @spec TOOLCHAIN-PIN-027
          service_container.update!(image: POSTGRES_IMAGE)

          docker_host = account.docker_hosts.find_or_create_by!(identifier: "screenshots-local") do |record|
            record.display_name = "Screenshot Local Host"
            record.backend_type = "local"
            record.callback_url = "/health/services"
            record.image_tag = "paid-agent:latest"
            record.enabled = true
            record.fallback_eligible = true
            record.manual_concurrency_limit = 3
            record.readiness_status = "ready"
            record.last_checked_at = Time.current
            record.last_ready_at = Time.current
            record.daemon_architecture = "linux/amd64"
            record.daemon_summary = "Docker Engine 27.0"
            record.image_status = "ready"
            record.required_network_status = "ready"
          end

          mcp_server_definition = McpServerDefinition.find_or_create_by!(account: account, name: "Screenshot MCP Server") do |record|
            record.transport = "stdio"
            record.install_type = "npx"
            record.command = "@modelcontextprotocol/server-filesystem"
          end

          playwright_mcp_definition = project.ensure_playwright_mcp_definition!

          agent_run = project.agent_runs.find_or_initialize_by(custom_prompt: "Capture screenshot route coverage")
          reset_agent_run!(agent_run) if agent_run.persisted?
          assign_agent_run_defaults!(agent_run)
          agent_run.save!

          preview_session = project.preview_sessions.find_or_initialize_by(token: "screenshots-preview-token")
          preview_session.assign_attributes(
            account: account,
            agent_run: agent_run,
            branch_name: "feature/screenshots-preview",
            container_id: "screenshots-preview-container",
            created_by: user,
            framework: project.detected_framework,
            tunnel_port: 8280,
            status: "ready",
            expires_at: 30.minutes.from_now
          )
          preview_session.save!

          prompt = Prompt.find_or_create_by!(account: account, slug: "screenshots.prompt") do |record|
            record.name = "Screenshots Prompt"
            record.category = "coding"
            record.active = true
          end

          current_prompt_version = prompt.current_version || prompt.create_version!(
            template: "Ship {{title}} safely",
            system_prompt: "You are a pragmatic coding assistant.",
            created_by: "screenshots",
            created_by_user: user,
            change_notes: "Initial screenshot seed"
          )

          pending_prompt_version = prompt.prompt_versions.pending_review.order(:id).first || prompt.create_pending_version!(
            template: "Ship {{title}} safely with extra review",
            system_prompt: "You are a pragmatic coding assistant.",
            created_by: "screenshots",
            created_by_user: user,
            change_notes: "Pending screenshot seed",
            parent_version: current_prompt_version
          )

          strategy = Strategy.find_or_create_by!(account: account, slug: "screenshots.strategy") do |record|
            record.name = "Screenshot Strategy"
            record.decision_type = "issue_execution"
            record.status = "active"
            record.selection_rules = {}
          end

          current_strategy_version = strategy.current_version || strategy.create_version!(
            content: { "mode" => "single" },
            provenance: { "source" => "screenshots_seed" },
            promotion_state: "active",
            created_by: "screenshots",
            created_by_user: user,
            promoted_at: Time.current,
            promoted_by_user: user,
            change_notes: "Initial screenshot strategy seed"
          ).tap { |version| strategy.update!(current_version: version) }

          pending_strategy_version = strategy.strategy_versions.pending_review.order(:id).first || strategy.create_pending_version!(
            content: { "mode" => "parallel" },
            provenance: { "source" => "screenshots_seed" },
            reasoning: "Increase parallel review coverage",
            change_notes: "Pending strategy review seed",
            created_by: "screenshots",
            created_by_user: user,
            parent_version: current_strategy_version
          )

          ab_test = prompt.ab_tests.where(name: "Screenshot A/B Test").first_or_create!(
            control_version: current_prompt_version,
            description: "Representative screenshot coverage",
            status: "draft",
            min_samples_per_variant: 30,
            confidence_threshold: 0.95
          )
          ab_test.ab_test_variants.find_or_create_by!(prompt_version: current_prompt_version) do |record|
            record.is_control = true
          end
          ab_test.ab_test_variants.find_or_create_by!(prompt_version: pending_prompt_version) do |record|
            record.is_control = false
          end

          provider_api_key = user.provider_api_keys.find_or_create_by!(name: "Screenshot OpenAI Key") do |record|
            record.api_service_type = "openai"
            record.api_key = "sk-test-#{'a' * 32}"
          end

          integration_credential = account.integration_credentials.find_or_create_by!(
            name: "Screenshot Claude Credential",
            service_key: "claude"
          ) do |record|
            record.created_by = user
            record.auth_kind = "api_key"
            record.secret = "sk-ant-#{'a' * 24}"
          end

          claude_login_session = ClaudeLoginSession.find_or_create_by!(
            account: account,
            credential_name: "Screenshot Claude Browser Login",
            created_by: user
          ) do |record|
            record.status = "awaiting_code"
            record.oauth_url = "https://claude.com/cai/oauth/authorize?code=true"
            record.metadata = {}
          end

          codex_login_session = CodexLoginSession.find_or_create_by!(
            account: account,
            credential_name: "Screenshot Codex Browser Login",
            created_by: user
          ) do |record|
            record.status = "awaiting_authorization"
            record.device_code = "screenshot-codex-device-code"
            record.user_code = "SCRE-EN01"
            record.verification_uri = "https://auth.openai.com/device?user_code=SCRE-EN01"
            record.metadata = {}
          end

          runner_credential = account.runner_credentials.find_or_create_by!(
            runner_key: provider.runner_key,
            name: "Screenshot #{Runner.display_name_for(provider.runner_key)} Setup Token"
          ) do |record|
            record.created_by = user
            record.auth_kind = "oauth_token"
            record.token = "sk-ant-oat01-#{'a' * 24}"
            record.long_lived = true
          end

          linear_token = account.linear_tokens.find_or_create_by!(name: "Screenshot Linear Token") do |record|
            record.created_by = user
            record.token = "lin_api_#{'a' * 32}"
            record.validation_status = "validated"
          end

          style_guide = StyleGuide.find_or_create_by!(project: project, name: "Screenshot Style Guide") do |record|
            record.account = account
            record.raw_content = "Prefer small methods and explicit tests."
            record.language = "ruby"
            record.active = true
          end

          marketplace_entry = account.marketplace_entries.find_or_create_by!(name: "Screenshot Catalog Entry") do |record|
            record.description = "Representative marketplace entry for screenshot capture coverage."
            record.entry_type = "workflow_strategy"
            record.provider = "openai"
            record.provider_format = "canonical_v1"
            record.usage_guidance = "Attach to runs that need a managed rollout workflow strategy."
            record.added_by_name = user.name.presence || "Screenshot User"
            record.added_by_email = user.email
            record.tags = [ "screenshots", "managed-platform" ]
            record.extension_points = [ "workflow_strategies", "prompts" ]
            record.certification_status = "verified"
            record.support_tier = "first_party"
            record.documentation_url = "https://docs.example.com/screenshots/catalog-entry"
            record.source_code_url = "https://github.com/example/screenshots-catalog-entry"
            record.certification_notes = "Seeded for screenshot coverage of marketplace entry detail and edit pages."
            record.team_scope = "account"
            record.status = "active"
          end
          marketplace_entry.current_version || marketplace_entry.create_version!(
            canonical_artifact: { "slug" => "screenshots.workflow_strategy", "entry_type" => "workflow_strategy" },
            renderers: { "default" => { "template" => "Use the managed rollout workflow strategy." } },
            compatibility_constraints: { "paid_version" => ">= 8.0" },
            review_metadata: { "certification_status" => "verified", "reviewed_by" => "screenshots" },
            changelog: "Initial screenshot seed version"
          )

          chat_session = ChatSession.where(account: account, title: "Screenshot Chat").first_or_create!(
            created_by: user,
            project: project,
            runner: provider,
            container_capability: "ready",
            container_requested_at: 10.minutes.ago,
            container_ready_at: 5.minutes.ago,
            status: "active"
          )

          project_version = ProjectVersion.find_or_create_by!(project: project, commit_sha: "f" * 40) do |record|
            record.branch = "main"
            record.committed_at = 1.day.ago
          end

          collector_run = CollectorRun.find_or_create_by!(project_version: project_version, collector_type: "screenshot_seed") do |record|
            record.status = "completed"
            record.started_at = 5.minutes.ago
            record.completed_at = 4.minutes.ago
            record.duration_ms = 60_000
            record.artifacts_count = 1
          end

          knowledge_artifact = KnowledgeArtifact.find_or_create_by!(
            collector_run: collector_run,
            content_hash: Digest::SHA256.hexdigest("screenshots-seed-artifact")
          ) do |record|
            record.project = project
            record.collector_type = collector_run.collector_type
            record.artifact_type = "route"
            record.scope_path = "config/routes.rb"
            record.identifier = "GET /screenshots"
            record.content = "Screenshot artifact seed"
            record.metadata = { source: "screenshots_seed" }
            record.status = "active"
          end

          KnowledgeChunk.find_or_create_by!(knowledge_artifact: knowledge_artifact, sequence: 0) do |record|
            record.project = project
            record.chunk_type = "definition"
            record.status = "active"
            record.content = "Screenshot artifact chunk seed"
            record.content_hash = Digest::SHA256.hexdigest("screenshots-seed-artifact-chunk")
          end

          KnowledgeRecommendation.find_or_create_by!(project: project, description: "Add database_schema collector") do |record|
            record.recommendation_type = "add_collector"
            record.collector_type = "database_schema"
            record.priority = "high"
            record.status = "pending"
            record.evidence = { reason: "No schema artifacts found" }
          end

          KnowledgeRecommendation.find_or_create_by!(project: project, description: "Remove stale api_docs collector") do |record|
            record.recommendation_type = "remove_collector"
            record.collector_type = "api_docs"
            record.priority = "medium"
            record.status = "pending"
            record.evidence = { reason: "Collector has produced no artifacts in 30 days" }
          end

          diagnosis_attempted_at = Time.current
          remediation_decision = RemediationDecision.find_or_create_by!(account: account, fingerprint: "screenshots-remediation-fingerprint") do |record|
            record.root_cause = "Runner fallback exhausted after repeated GitHub API rate limits"
            record.confidence = 0.88
            record.evidence_pointers = [ "runner_attempts[0].error_message" ]
            record.proposed_action = "disable_runner_fallback"
            record.action_target_type = "runner"
            record.action_target_id = provider.id.to_s
            record.action_target_metadata = {}
            record.status = "proposed"
            record.revert_data = {}
            record.pre_remediation_failure_count = 3
            record.occurrence_count = 1
            record.diagnosis_attempted_on = diagnosis_attempted_at.to_date
            record.diagnosis_attempt_count_on_day = 1
            record.last_diagnosis_attempt_at = diagnosis_attempted_at
          end

          WorkflowState.find_or_create_by!(temporal_workflow_id: "github-poll-#{project.id}") do |record|
            record.project = project
            record.workflow_type = "GitHubPollWorkflow"
            record.status = "running"
            record.started_at = 1.hour.ago
          end

          {
            "user" => { "id" => user.id, "email" => user.email, "password" => password },
            "project" => { "id" => project.id, "name" => project.name, "slug" => project.repo },
            "preview_session" => { "id" => preview_session.id },
            "clarifying_issue" => { "id" => clarifying_issue.id, "github_number" => clarifying_issue.github_number },
            "runner" => { "id" => provider.id, "name" => provider.display_name },
            "github_installation" => { "id" => github_installation.id, "account_login" => github_installation.account_login },
            "github_token" => { "id" => github_token.id, "name" => github_token.name },
            "integration_credential" => { "id" => integration_credential.id, "name" => integration_credential.name },
            "claude_login_session" => { "id" => claude_login_session.id, "external_id" => claude_login_session.external_id },
            "codex_login_session" => { "id" => codex_login_session.id, "external_id" => codex_login_session.external_id },
            "runner_credential" => { "id" => runner_credential.id, "name" => runner_credential.name },
            "linear_token" => { "id" => linear_token.id, "name" => linear_token.name },
            "provider_api_key" => { "id" => provider_api_key.id, "name" => provider_api_key.name },
            "service_container" => { "id" => service_container.id, "name" => service_container.name },
            "docker_host" => { "id" => docker_host.id, "name" => docker_host.display_name },
            "mcp_server_definition" => { "id" => mcp_server_definition.id, "name" => mcp_server_definition.name },
            "playwright_mcp_definition" => { "id" => playwright_mcp_definition.id, "name" => playwright_mcp_definition.name },
            "agent_run" => { "id" => agent_run.id },
            "prompt" => { "id" => prompt.id, "name" => prompt.name },
            "pending_prompt_version" => { "id" => pending_prompt_version.id },
            "strategy" => { "id" => strategy.id, "name" => strategy.name },
            "pending_strategy_version" => { "id" => pending_strategy_version.id },
            "ab_test" => { "id" => ab_test.id },
            "style_guide" => { "id" => style_guide.id, "name" => style_guide.name },
            "marketplace_entry" => { "id" => marketplace_entry.id, "name" => marketplace_entry.name },
            "chat_session" => { "id" => chat_session.id, "name" => chat_session.title },
            "knowledge_artifact" => { "id" => knowledge_artifact.id },
            "remediation_decision" => { "id" => remediation_decision.id },
            "change_intent" => { "id" => change_intent.id },
            "shadow_evaluation" => { "id" => shadow_evaluation.id },
            "facet_confidence_issue" => { "id" => clarifying_issue.id },
            "facet_confidence_evaluation" => { "id" => facet_confidence_evaluation.id },
            "installation_project" => { "id" => installation_project.id, "name" => installation_project.name }
          }
        end

        private

        def reset_agent_run!(agent_run)
          agent_run.agent_run_logs.destroy_all
          agent_run.agent_run_phases.destroy_all
          agent_run.quality_metrics.destroy_all
          agent_run.model_selection&.destroy
          agent_run.created_at = Time.current
        end

        def assign_agent_run_defaults!(agent_run)
          agent_run.assign_attributes(
            agent_type: "codex", goal: "create_pr", status: "queued",
            issue_id: nil, source_pull_request_number: nil,
            temporal_workflow_id: nil, temporal_run_id: nil,
            started_at: nil, completed_at: nil, duration_seconds: nil,
            container_id: nil, service_container_ids: [],
            error_message: nil, pull_request_url: nil, pull_request_number: nil,
            created_issue_url: nil, created_issue_number: nil,
            review_url: nil, review_posted_at: nil,
            result_commit_sha: nil, base_commit_sha: nil,
            worktree_path: nil, branch_name: nil,
            runner_id: nil,
            runners_attempted: [], final_runner: nil, runner_switches: 0,
            iterations: 0, cost_cents: 0,
            tokens_input: 0, tokens_output: 0,
            trigger_type: "automatic",
            token_limit_status: nil, cross_repo_issues: []
          )
        end
      end
    end
  end
end
