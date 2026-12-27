# frozen_string_literal: true

require_relative "routes/pghero_development_routes"

Rails.application.routes.draw do
  mount RailsPerformance::Engine, at: "rails/performance" if defined?(RailsPerformance)
  mount Dial::Engine, at: "dial" if defined?(Dial::Engine)
  PgHeroDevelopmentRoutes.draw(self)

  devise_for :users, controllers: { registrations: "users/registrations" }

  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  # Kept for docker-compose backward compatibility.
  get "up" => "rails/health#show", :as => :rails_health_check
  # Cloud-deployment health probes (see app/controllers/health_controller.rb):
  #   /ready — readiness: DB, Redis, Temporal, Qdrant (gate traffic routing)
  #   /live  — liveness: process is up (trigger restart if hung)
  get "ready", to: "health#readiness"
  get "live", to: "health#liveness"
  # Legacy aliases (backward compatibility for existing integrations).
  get "health/services", to: "health#show"
  get "health/liveness", to: "health#liveness"
  get "health/readiness", to: "health#readiness"
  get "previews/:token(/*path)", to: "previews#show", as: :preview

  # Render dynamic PWA files from app/views/pwa/* (remember to link manifest in application.html.erb)
  # get "manifest" => "rails/pwa#manifest", as: :pwa_manifest
  # get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  # Notifications
  resources :notifications, only: [ :index ] do
    patch :read, on: :member
    patch :dismiss, on: :member
    post :mark_all_read, on: :collection
  end
  resources :remediation_decisions, only: [ :show ] do
    post :apply, on: :member
    post :dismiss, on: :member
    post :revert, on: :member
  end

  # Onboarding wizard
  resource :onboarding, only: [ :show, :update ], controller: "onboarding" do
    post :skip
  end

  # Dashboard for authenticated users
  get "dashboard", to: "dashboard#show"
  get "dashboard/live", to: redirect("/dashboard")
  get "dashboard/metrics", to: "dashboard#metrics", as: :dashboard_metrics
  get "dashboard/performance", to: "dashboard#performance", as: :dashboard_performance
  get "dashboard/decision_metrics", to: "dashboard#decision_metrics", as: :dashboard_decision_metrics
  get "dashboard/eligibility_breakdown", to: "dashboard#eligibility_breakdown", as: :dashboard_eligibility_breakdown
  get "dashboard/queue_preview", to: "dashboard#queue_preview", as: :dashboard_queue_preview
  get "dashboard/recent_activity", to: "dashboard#recent_activity", as: :dashboard_recent_activity
  get "dashboard/runner_health", to: "dashboard#runner_health", as: :dashboard_runner_health
  get "dashboard/queue_health", to: "dashboard#queue_health", as: :dashboard_queue_health
  get "dashboard/github_health", to: "dashboard#github_health", as: :dashboard_github_health
  get "dashboard/auth_health", to: "dashboard#auth_health", as: :dashboard_auth_health
  get "dashboard/knowledge_stats", to: "dashboard#knowledge_stats", as: :dashboard_knowledge_stats
  get "dashboard/pr_cycle_time", to: "dashboard#pr_cycle_time", as: :dashboard_pr_cycle_time
  get "inbox", to: "inbox#index", as: :inbox
  get "inbox/count", to: "inbox#count", as: :inbox_count
  get "inbox/disabled-phases", to: "inbox#index", as: :inbox_disabled_phases, defaults: { scope: "disabled_phases" }
  get "inbox/removed", to: "inbox#index", as: :inbox_removed, defaults: { scope: "removed" }
  get "inbox/partial-closeout-guide", to: "inbox#partial_closeout_guide", as: :partial_closeout_guide
  post "design_artifact_findings/:id/resolve", to: "design_artifact_findings#resolve", as: :resolve_design_artifact_finding
  post "design_artifact_findings/:id/file_issue", to: "design_artifact_findings#file_issue", as: :file_issue_design_artifact_finding
  post "design_artifact_findings/:id/repair_document_links", to: "design_artifact_findings#repair_document_links", as: :repair_document_links_design_artifact_finding
  post "design_artifact_findings/:id/recheck", to: "design_artifact_findings#recheck", as: :recheck_design_artifact_finding
  post "inbox/:entry_id/interactive_chat", to: "inbox#open_chat", as: :inbox_interactive_chat
  # RDR-077: personal removal is presentation-only and per user.
  post "inbox/:entry_id/remove", to: "inbox#remove_entry", as: :inbox_entry_remove
  post "inbox/:entry_id/restore", to: "inbox#restore_entry", as: :inbox_entry_restore
  post "inbox/:entry_id/layered-verification-decision", to: "inbox#decide_layered_verification_finding",
    as: :inbox_layered_verification_finding_decision
  post "inbox/:entry_id/resolve-verified-layered-verification-finding",
    to: "inbox#resolve_verified_layered_verification_finding", as: :resolve_verified_layered_verification_finding
  get "inbox/:entry_id/supplement", to: "inbox#supplement", as: :inbox_entry_supplement
  get "inbox/:entry_id/history", to: "inbox#history", as: :inbox_entry_history
  get "inbox/:entry_id", to: "inbox#show", as: :inbox_entry
  get "dashboard/inbox", to: "legacy_inbox_redirects#index", as: :dashboard_inbox
  get "dashboard/inbox/entries/:entry_kind/:entry_id", to: "legacy_inbox_redirects#show", as: :dashboard_inbox_entry
  get "dashboard/needs_input", to: "dashboard#needs_input", as: :dashboard_needs_input
  post "dashboard/cycle_analyses", to: "dashboard#start_cycle_analysis", as: :dashboard_cycle_analyses
  post "dashboard/cycle_analysis_repairs", to: "dashboard#repair_cycle_analysis", as: :dashboard_cycle_analysis_repairs
  post "dashboard/cancel_run/:id", to: "dashboard#cancel_run", as: :dashboard_cancel_run

  # Integrations hub
  resources :integrations, only: [ :index, :new ]
  resources :integration_credentials, only: [ :index, :new, :create, :show, :destroy ]
  resource :runner_login_flow, only: [ :new ]
  resources :claude_login_sessions, only: [ :new, :create, :show, :update ]
  resources :codex_login_sessions, only: [ :new, :create, :show, :update ]

  # GitHub tokens management
  resources :github_tokens, only: [ :index, :new, :create, :show, :destroy ] do
    get :repositories, on: :member
    get :owners, on: :member
    get :validation_status, on: :member
    post :retry_validation, on: :member
  end

  resources :github_installations, only: [ :index, :show ] do
    get :repositories, on: :member
    get :migrate, on: :member, as: :migrate_project, action: :migrate_projects
    post :migrate, on: :member, action: :migrate_from_token
    post :check_access, on: :member
  end

  # GitHub App install/callback lifecycle for the paid-agents App.
  # The install endpoint 302s to GitHub's install URL with a CSRF state token.
  # The callback persists the GithubInstallation record asynchronously.
  get "github_app/install", to: "github_app/installations#install", as: :github_app_install
  get "github_app/callback", to: "github_app/installations#callback", as: :github_app_callback

  # Linear tokens management
  resources :linear_tokens, only: [ :index, :new, :create, :show, :destroy ] do
    patch :sync_settings, on: :collection
  end

  # Issue tracker configurations (account/user/project-level)
  resources :tracker_configurations, only: [ :index, :show, :create, :update, :destroy ]

  # RDR-079: account-scoped unified work-item browser.
  # @spec UNIFIED-WORK-ITEMS-004 UNIFIED-WORK-ITEMS-005
  resources :work_items, only: [ :index, :show ] do
    collection do
      post :bulk_assign
    end
    member do
      get :start_run
      post :assign
      post :clear_review_flag
    end
  end

  # LLM provider API keys
  resources :provider_api_keys, only: [ :index, :new, :create, :show, :edit, :update, :destroy ]

  # User settings (singleton resource — one per user)
  resource :user_settings, only: [ :edit, :update ]

  # Personal access tokens for the /api/v1 mobile namespace (web management UI)
  resources :personal_access_tokens, only: %i[index new create destroy]

  # Customer-facing account administration
  resource :account, only: [ :show, :update ]
  resource :account_roi_dashboard, only: [ :show ], controller: "accounts/roi_dashboards" do
    get :export
  end
  resource :account_compliance_dashboard, only: [ :show, :update ], controller: "accounts/compliance_dashboards" do
    get :export
  end
  resource :account_operations_dashboard, only: [ :show, :update ], controller: "accounts/operations_dashboards" do
    get :export
  end
  resources :account_memberships, only: [ :create, :update, :destroy ]
  resource :account_ownership_transfer, only: [ :create ]
  resource :account_lifecycle, only: [ :update ]
  resources :docker_hosts, except: [ :new, :destroy ] do
    patch :disable, on: :member
    get :setup, on: :member
    patch :setup, on: :member, action: :update_setup
    post :setup_helper, on: :member
  end
  resource :account_docker_host_preferences, only: [ :update ]

  # Account audit log
  resources :account_audit_logs, only: [ :index ] do
    get :export, on: :collection
  end

  # Account tenant configuration
  resource :tenant_configuration, only: [ :edit, :update ]

  # Account-level pre-commit requirements (defaults inherited by all projects)
  resources :account_pre_commit_requirements, only: [ :index, :show, :create, :update, :destroy ]

  # Account-level egress allowlist entries (defaults inherited by all projects)
  resources :account_egress_allowlist_entries,
    only: [ :index, :show, :create, :update, :destroy ],
    controller: "accounts/egress_allowlist_entries"

  # User-level pre-commit requirements (per-user overrides)
  resources :user_pre_commit_requirements, only: [ :index, :show, :create, :update, :destroy ]

  # Account-level PR templates (defaults inherited by all projects)
  resources :account_pr_templates, only: [ :index, :show, :create, :update, :destroy ]

  # User-level PR templates (per-user overrides)
  resources :user_pr_templates, only: [ :index, :show, :create, :update, :destroy ]
  resources :runners, except: :show do
    patch :settings, on: :collection
    post :test_agent, on: :member
    resources :runner_credentials, only: [ :index, :new, :create, :show, :destroy ]
  end
  resources :free_models, only: :index, controller: "free_models" do
    patch :project_preferences, on: :collection
  end

  # Service container management
  resources :service_containers
  # MCP server definitions management
  resources :mcp_server_definitions
  resources :marketplace_entries
  resource :marketplace_entry_pdf_import, only: [ :new, :create ], controller: "marketplace_entry_pdf_imports"

  # All agent runs across projects
  resources :agent_runs, only: [ :index ] do
    collection do
      post :pause_scheduler
      post :resume_scheduler
    end
  end

  # Exception incidents (captured by the exception-handling pipeline)
  resources :exception_incidents, only: [ :index ]

  # Prompt management
  resources :prompts do
    get :diff, on: :member
    resources :ab_tests, only: [ :index, :show, :new, :create ] do
      post :start, on: :member
      post :cancel, on: :member
      post :promote, on: :member
    end
    resources :reviews, only: [ :index, :show, :update ], controller: "prompt_reviews" do
      post :approve, on: :member
      post :reject, on: :member
    end
  end

  # Account-wide pending prompt review queue
  get "prompt_reviews", to: "prompt_reviews#queue", as: :prompt_reviews_queue

  resources :strategies, only: [] do
    resources :reviews, only: [ :index, :show, :update ], controller: "strategy_reviews" do
      post :approve, on: :member
      post :reject, on: :member
    end
  end

  get "strategy_reviews", to: "strategy_reviews#queue", as: :strategy_reviews_queue

  # Plan review management for pending feature decomposition plans
  resources :plan_reviews, only: [ :index ] do
    post :approve, on: :member
    post :reject, on: :member
    post :revise, on: :member
  end

  # Feature intent design-decision approval (RDR-066)
  resources :feature_intents, only: [ :index ] do
    post :approve, on: :member
    post :cancel, on: :member
    post "decisions/:decision_id/respond", to: "feature_intents#respond_to_decision", on: :member, as: :respond_to_decision
    post :reopen, on: :member
  end

  # Style guide management
  resources :style_guides do
    post :compress, on: :member
    post :extract, on: :collection
  end

  # Quality metrics dashboard
  resource :quality_dashboard, only: [ :show ]

  # Knowledge search and artifacts
  get "knowledge/search", to: "knowledge/search#index", as: :knowledge_search
  get "knowledge/search/results", to: "knowledge/search#search", as: :knowledge_search_results
  resources :knowledge_artifacts, only: [ :show ], controller: "knowledge/artifacts", as: :knowledge_artifacts

  # Projects management
  resources :projects do
    resources :closeout_evidence, only: :create, controller: "projects/closeout_evidence"
    # @spec PARTIAL-CLOSEOUT-072
    resources :closeout_requirement_withdrawals, only: :create, controller: "projects/closeout_requirement_withdrawals"
    resource :apple_verification, only: [ :show, :update ], controller: "projects/apple_verifications" do
      get :compare
      get :artifact
      post :approve
      post :rerun
      post :cancel
      post :waive
      post :destroy_retained_vm
    end
    post :toggle_auto_pick, on: :member
    post :refresh_code_scanning_availability, on: :member
    post :enable_dependabot_alerts, on: :member
    post :toggle_auto_merge, on: :member
    post :toggle_pause, on: :member
    post :update_issue_control_state, on: :member
    post :start_lid, on: :member
    post :start_setup_chat, on: :member
    post :finish_setup, on: :member
    post :quality_resume, on: :member
    post :cleanup_stale_runs, on: :member
    post :start_preview, on: :member
    post :stop_preview, on: :member
    post :restart_preview, on: :member
    post :detect_screenshot_settings, on: :member
    post :commit_screenshot_config, on: :member
    resource :workflow_status, only: [ :show ] do
      post :restart
    end
    resource :quality_dashboard, only: [ :show ], controller: "projects/quality_dashboards" do
      get :export
    end
    resource :bundle_performance_dashboard, only: [ :show ], controller: "projects/bundle_performance_dashboards"
    resource :scaling_dashboard, only: [ :show ], controller: "projects/scaling_dashboards"
    resource :roi_dashboard, only: [ :show ], controller: "projects/roi_dashboards" do
      get :export
    end
    resource :quality_thresholds, only: [ :update ], controller: "projects/quality_thresholds"
    # RDR-077: phase defaults, migration preview, and grant revocation.
    resource :automation_phases, only: [ :show, :update ], controller: "projects/automation_phases" do
      get :preview
      delete "continuation_grants/:id", to: "projects/automation_phases#revoke_grant", as: :continuation_grant
      patch "continuation_grants/:id", to: "projects/automation_phases#extend_grant", as: :extend_continuation_grant
    end
    # RDR-080: the project delegation posture selection.
    # @spec PROJECT-DELEGATION-001
    resource :delegation_posture, only: [ :update ], controller: "projects/delegation_postures"
    resource :staged_closeout_adoption, only: [ :show, :update ], controller: "projects/staged_closeout_adoptions" do
      post :mappings, action: :create_mapping
      delete "mappings/:id", to: "projects/staged_closeout_adoptions#revoke_mapping", as: :mapping
      post "mappings/:id/policy_amendment", to: "projects/staged_closeout_adoptions#amend_policy", as: :mapping_policy_amendment
      post "mappings/:id/policy_amendment/preview", to: "projects/staged_closeout_adoptions#preview_policy_amendment",
        as: :mapping_policy_amendment_preview
    end
    resource :cost_snapshot, only: [ :show ], controller: "projects/cost_snapshots"
    resource :cost_dashboard, only: [ :show ], controller: "projects/cost_dashboards"
    resource :docker_host_preference, only: [ :update ], controller: "projects/docker_host_preferences"
    resource :interop_settings, only: [ :update ], controller: "projects/interop_settings"
    resources :roi_benchmarks, only: [ :create, :destroy ], controller: "projects/roi_benchmarks"
    resource :screenshot_config, only: [], controller: "projects/screenshot_configs" do
      post :detect
    end
    resources :cost_budgets, only: [ :create, :update, :destroy ], controller: "projects/cost_budgets"
    resources :interoperability_imports, only: [ :create ], controller: "projects/interoperability_imports"
    resources :connector_events, only: [ :index ], controller: "projects/connector_events"
    resources :maintenance_runs, only: [ :new, :create ], controller: "projects/maintenance_runs"
    resources :agent_runs, only: [ :index, :show, :new, :create ], controller: "projects/agent_runs" do
      post :request_continuation, on: :collection
      post :request_acceptance_audit, on: :collection
      post :request_layered_verification_audit, on: :collection
      post :validate_technical_prerequisite, on: :collection
      post :validate_local_snapshot, on: :collection
      post :resolve_closeout, on: :collection
      post :link_prerequisite, on: :collection
      post :cancel, on: :member
      post :retry, on: :member
      post :refresh_auth, on: :member
      post :diagnose_error, on: :member
      post :resume, on: :member
      post :retry_source_closure, on: :member
      post :reassess_conflict_repair_scope, on: :member
      post :grant_time_limit_recovery, on: :member
      post :terminate, on: :member
      post :promote_session_summary, on: :member
      get :provenance, on: :member
      post :quick_create, on: :collection
      post :bootstrap_readiness, on: :collection
      post :bump_priority, on: :collection
      post :prioritize_first_implementation, on: :collection
      post :toggle_auto_continue_pause, on: :collection
      post :unblock_escalation, on: :collection
      post :resume_manual_review, on: :collection
      post :resolve_reopen_review, on: :collection
      post :authorize_scanner_remediation, on: :collection
      post :clear_retry_abandonment, on: :collection
      get :docker_host_options, on: :collection
    end
    resources :pre_commit_requirements, only: [ :index, :show, :create, :update, :destroy ],
      controller: "projects/pre_commit_requirements"
    resources :egress_allowlist_entries,
      only: [ :index, :show, :create, :update, :destroy ],
      controller: "projects/egress_allowlist_entries"
    resources :pr_templates, only: [ :index, :show, :create, :update, :destroy ],
      controller: "projects/pr_templates"
    resources :project_service_containers, only: [ :create, :destroy ], controller: "projects/service_containers"
    resources :project_mcp_servers, only: [ :create, :destroy ], controller: "projects/mcp_servers"
    resources :issues, only: [], controller: "projects/issues" do
      member do
        post :toggle_pause
      end
      resource :merge_subscription, only: [ :show, :create, :destroy ],
        controller: "projects/issue_merge_subscriptions"
      resource :clarifying_questions, only: [ :show, :create ],
        controller: "projects/clarifying_questions"
      post "clarifying_questions/chat", to: "projects/clarifying_questions#chat", as: :clarifying_questions_chat
    end
    # RDR-079: the project page's assigned unified work items.
    # @spec UNIFIED-WORK-ITEMS-004 UNIFIED-WORK-ITEMS-005
    resources :work_items, only: [ :index ], controller: "projects/work_items" do
      member do
        post :set_default_execution
      end
    end
    resources :change_intents, only: [ :show ], controller: "projects/change_intents" do
      member do
        post :approve
        post :discard
        post :request_changes
      end
    end
    resources :intent_conformance_decisions, only: [ :create ],
      controller: "projects/intent_conformance_decisions"
    # @spec LAYERED-VERIFY-023
    resources :layered_verification_review_packages, only: [ :index, :show ],
      controller: "projects/layered_verification_review_packages" do
      post :approve, on: :member
    end
    # Solo-maintainer RDR-067 shadow evaluation (#4594): blinded labeling
    # screen, freeze, reviewer execution, revisions, and report.
    resources :shadow_evaluations, only: [ :new, :show, :create ],
      controller: "projects/shadow_evaluations" do
      member do
        get :evidence
        post :label
        post :skip
        post :freeze
        post :revise
        post :execute
        post :cancel
      end
    end
    # Facet-confidence closeout evaluation (#4596): blinded reference
    # judgments over the frozen RDR-070 corpus, freeze, and the compiled
    # report that returns to the originating Inbox item.
    resources :facet_confidence_evaluations, only: [ :new, :show, :create ],
      controller: "projects/facet_confidence_evaluations" do
      member do
        post :label
        post :skip
        post :freeze
        post :revise
      end
    end
    post :detect_services, on: :member
    resource :context_intake, only: [ :show, :create, :update ],
      controller: "knowledge/context_intake" do
      post :complete
    end
    resource :pdf_knowledge_import, only: [ :new, :create ], controller: "projects/pdf_knowledge_imports"
    resource :okf_export, only: [ :new, :create ], controller: "projects/okf_exports"
    post :ensure_labels, on: :member
    post :cleanup_paid_labels, on: :member

    resources :knowledge_recommendations, only: [ :index, :update ],
      controller: "projects/knowledge_recommendations"

    resources :convention_settings, only: [ :index ], controller: "projects/convention_settings" do
      post :update_override, on: :collection
      patch :update_recommendation, on: :collection
    end

    resource :health_check, only: [ :show ], controller: "projects/health_check", path: :health do
      post :refresh
    end

    # Project-scoped knowledge browsing and search
    namespace :knowledge do
      resources :browse, only: [ :index, :show ]
      get "search", to: "search#project_search", as: :search
      get "search/results", to: "search#project_search_results", as: :search_results
      get "quality", to: "quality#show", as: :quality
    end

    # Preview session lifecycle. The iframe "show" page is served at /previews/:id
    # (top-level) below; only lifecycle actions nest here so they never collide
    # with the PreviewsProxy middleware path /previews/:token/*.
    resources :preview_sessions, only: [], controller: "previews" do
      member do
        post :stop
      end
    end
  end

  # Live preview iframe wrapper. The proxied app content lives at
  # /previews/:token/* (served by the PreviewsProxy middleware); this show page
  # is the exact /previews/:id which the middleware does not intercept.
  get "/previews/:id", to: "previews#show", as: :preview_session

  # API endpoints for agent containers
  namespace :api do
    # Versioned mobile API namespace (MOBILE-API): bearer-token
    # authenticated, JSON + SSE. The stub probe route (#4238) verifies the
    # auth boundary; inbox (#4239) and chat (#4240) endpoints land here next.
    namespace :v1 do
      get "probe", to: "probe#show"
      get "probe/stream", to: "probe#stream"
      get "inbox", to: "inbox#index"
      get "inbox/count", to: "inbox#count"
      get "inbox/entries/:entry_id", to: "inbox#show"
      post "inbox/entries/:entry_id/chat", to: "inbox#chat"
      post "inbox/entries/:entry_id/resolve_reopen_review", to: "inbox#resolve_reopen_review"
      post "inbox/entries/:entry_id/resolve_verified_layered_verification_finding",
        to: "inbox#resolve_verified_layered_verification_finding"
      # RDR-077: the same personal removal surface as the web Inbox.
      post "inbox/entries/:entry_id/remove", to: "inbox#remove_entry"
      post "inbox/entries/:entry_id/restore", to: "inbox#restore_entry"
      post "feature_intents/:id/cancel", to: "feature_intents#cancel"
      post "feature_intents/:id/reopen", to: "feature_intents#reopen"
      post "projects/:project_id/outcome_feedback", to: "outcome_feedback#create"
      post "projects/:project_id/outcome_feedback/:id/withdraw", to: "outcome_feedback#withdraw"
      # RDR-080 surface parity: the shared delegation projection over the
      # mobile API.
      # @spec PROJECT-DELEGATION-005
      get "projects/:project_id/delegation", to: "projects/delegation#show"
      resource :automation_phases, only: %i[show update],
        controller: "projects/automation_phases", path: "projects/:project_id/automation_phases" do
        delete "continuation_grants/:id", action: :revoke_grant
        patch "continuation_grants/:id", action: :extend_grant
      end
      resource :staged_closeout_adoption, only: %i[show update],
        controller: "projects/staged_closeout_adoptions", path: "projects/:project_id/staged_closeout_adoption" do
        post :mappings, action: :create_mapping
        delete "mappings/:id", action: :revoke_mapping
        post "mappings/:id/policy_amendment", action: :amend_policy
        post "mappings/:id/policy_amendment/preview", action: :preview_policy_amendment
      end
      get "projects/:project_id/design_artifact_findings", to: "design_artifact_findings#index"
      post "projects/:project_id/design_artifact_findings/:id/resolve", to: "design_artifact_findings#resolve"
      post "projects/:project_id/design_artifact_findings/:id/file_issue", to: "design_artifact_findings#file_issue"
      post "projects/:project_id/design_artifact_findings/:id/repair_document_links", to: "design_artifact_findings#repair_document_links"
      post "projects/:project_id/design_artifact_findings/:id/recheck", to: "design_artifact_findings#recheck"
      resources :projects, only: [] do
        resources :layered_verification_review_packages,
          controller: "projects/layered_verification_review_packages", only: %i[index show] do
          post :approve, on: :member
        end
        resources :maintenance_runs, controller: "projects/maintenance_runs", only: %i[create show] do
          get :types, on: :collection
          post :cancel, on: :member
        end
      end
      scope "chat" do
        resources :sessions, controller: "chat_sessions", only: %i[index create show update destroy] do
          patch :archive, on: :member
          patch :unarchive, on: :member
          patch :reopen, on: :member
          resources :messages, controller: "chat_messages", only: %i[index create] do
            post :resolve, on: :member
          end
          resources :investigations, controller: "chat_investigations", only: %i[index create show] do
            post :cancel, on: :member
          end
          resources :diagrams, controller: "chat_diagrams", only: [] do
            resources :comments, controller: "chat_diagram_comments", only: :create
          end
        end
      end
    end

    resources :projects, only: [] do
      resource :external_agent_contract, only: [ :show ], controller: "projects/external_agent_contracts"
      resources :external_agent_runs, only: [ :create ], controller: "projects/external_agent_runs"
      resources :connector_events, only: [ :create ], controller: "projects/connector_events"
    end

    get "metrics", to: "metrics#show"
    match "proxy/anthropic/*path", to: "secrets_proxy#anthropic", via: :post, format: false
    match "proxy/openai/*path", to: "secrets_proxy#openai", via: [ :get, :post ], format: false
    match "proxy/google/*path", to: "secrets_proxy#google", via: :post, format: false
    post "proxy/standalone-text-credential", to: "standalone_text_credentials#show"
    match "proxy/github/*path", to: "github_proxy#proxy", via: [ :get, :post, :patch ], format: false
    get "proxy/knowledge/search", to: "proxy/knowledge_search#search"
    get "proxy/knowledge/map", to: "proxy/knowledge_map#show"
    get "proxy/research/fetch", to: "proxy/research#fetch"
    get "proxy/research/search", to: "proxy/research#search"
    get "proxy/git-credentials", to: "git_credentials#show"
    get "proxy/application-diagnostics", to: "application_diagnostics#show"
    put "proxy/application-diagnostics", to: "application_diagnostics#capture"

    get "knowledge/search", to: "knowledge_search#search"
    get "knowledge/resolve", to: "knowledge_search#resolve"
    get "knowledge/map", to: "knowledge_map#show"
    get "knowledge/quality", to: "knowledge_quality#show"
    get "knowledge/audit", to: "knowledge_audit#index"
    resources :marketplace_entries, only: [ :index, :show ]

    # GitHub webhook receiver for PR reviews, merges, and comments
    post "github_webhooks", to: "github_webhooks#create"

    # GitHub App installation lifecycle webhooks (installation.*,
    # installation_repositories.*). Authenticated via the shared App
    # webhook secret, not per-project.
    post "webhooks/github_app", to: "github_app/webhooks#create", as: :github_app_webhook

    # MCP server endpoint for chat agent tool use
    scope :mcp do
      get "sse", to: "mcp#sse", as: :mcp_sse
      post "call", to: "mcp#call", as: :mcp_call
    end

    # Billing API for external billing system integration
    get "billing/usage", to: "billing#usage"
    get "billing/plan", to: "billing#plan"
    get "billing/periods", to: "billing#periods"
    get "billing/periods/:id", to: "billing#show_period", as: :billing_period
    get "billing/invoices", to: "billing#invoices"
    get "billing/invoices/:id", to: "billing#show_invoice", as: :billing_invoice
  end

  # Chat sessions and messages
  resources :chat_sessions, path: "chat", only: %i[index create show update destroy] do
    patch :archive, on: :member
    patch :unarchive, on: :member
    patch :reopen, on: :member
    post :clone_project, on: :member
    collection do
      get :sidebar_page
      get :runner_model_options
    end
    member do
      get :older_messages
      get :tool_history
      get :recent_messages
    end
    resources :chat_messages, path: "messages", only: %i[index create] do
      member do
        post :resolve
      end
    end
    resources :chat_diagrams, only: [] do
      resources :comments, controller: "chat_diagram_comments", only: :create
    end
  end

  authenticate :user, ->(user) { user.operator? } do
    mount_avo at: "/admin"
  end

  # Self-hosted GitHub App manifest setup. Must be declared before the
  # catch-all /admin fallback so that /admin/github_app/setup is routed to
  # this controller rather than `operator_console_access#show`.
  scope "/admin/github_app", as: :admin_github_app do
    get "setup", to: "admin/github_app/setup#show", as: :setup
    post "setup", to: "admin/github_app/setup#create"
    get "setup/callback", to: "admin/github_app/setup#callback", as: :setup_callback
  end

  match "/admin(/*path)", to: "operator_console_access#show", via: :all

  # Defines the root path route ("/")
  root "dashboard#show"
end
