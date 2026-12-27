# frozen_string_literal: true

# Disposable upgrade authority and fence model for the RDR-087 qualification
# task #6286.
#
# RDR-087 is Accepted, not Final, and this file is a qualification artifact
# only: it is loaded by the test suite alone, changes no project setting,
# activates no feature and mutates no operating resource. It exists to
# exercise the authority and fence semantics the coordinated-upgrades design
# requires -- merge-off versus an explicit policy_scoped grant, forged security
# labels, tenant versus platform authority, revocation, the shared-service
# veto, and the provision/claim/bind/janitor/reconciliation races -- and to
# record an attributable receipt for every decision.
#
# @spec UPGRADE-002 @spec UPGRADE-003 @spec UPGRADE-004 @spec UPGRADE-005
# @spec UPGRADE-006 @spec UPGRADE-007 @spec UPGRADE-023 @spec UPGRADE-024
# @spec UPGRADE-025 @spec UPGRADE-039
module Rdr087UpgradeQualification
  # The delegated endpoints, in delegation order. A policy endpoint only
  # authorizes the actions at or below it.
  ENDPOINT_ORDER = %w[off report prepare_pr merge adopt].freeze

  # The endpoint an action requires.
  REQUIRED_ENDPOINT = {
    discover: "report",
    prepare_pr: "prepare_pr",
    merge: "merge",
    adopt: "adopt"
  }.freeze

  # The tracks select their endpoint independently.
  TRACKS = %w[routine security].freeze

  # An actor of the upgrade lifecycle. +trusted+ records whether the actor's
  # own authority is verified rather than asserted by a label, branch name,
  # pull-request text or agent claim. +fence_protocol+ records whether the
  # actor honors the shared drain fence; a legacy actor does not.
  Actor = Data.define(:id, :kind, :account_id, :trusted, :fence_protocol) do
    def tenant_owner? = kind == :tenant_owner
    def platform_operator? = kind == :platform_operator
    def honors_fence? = fence_protocol == true
  end

  # A versioned upgrade plan. +classification_source+ records where the
  # security classification came from: only a verified advisory record may
  # authorize a security track.
  Plan = Data.define(:id, :version, :track, :endpoint, :target_kind, :target_id, :target_account_id,
    :scope, :advisory_verified, :classification_source, :enrolled) do
    def security? = track == "security"
    def platform_target? = target_kind == :platform
  end

  # A scoped delegation bound to one plan version and one scope set.
  Grant = Data.define(:plan_id, :plan_version, :track, :endpoint, :scope, :source, :revoked_at) do
    def revoked? = !revoked_at.nil?
  end

  # The routine and security endpoint selection.
  Policy = Data.define(:routine_endpoint, :security_endpoint) do
    def endpoint_for(track)
      track.to_s == "security" ? security_endpoint : routine_endpoint
    end
  end

  # A shared-service drain fence.
  Fence = Data.define(:service_id, :epoch, :released) do
    def active? = epoch.positive? && !released
  end

  # An upgrade resource lease. A lease outlives the agent references that
  # created it.
  Lease = Data.define(:resource_id, :plan_id, :expires_at)

  # A journal entry recorded for an upgrade resource.
  JournalEntry = Data.define(:resource_id, :kind, :reconciled)

  # A consumer of a shared service and its effective consent.
  Consumer = Data.define(:project_id, :consent)

  # A configured shared service owned by one account.
  Service = Data.define(:id, :owner_account_id, :image)

  # An explicitly delegated, exact artifact approval. It is scoped to one
  # service and never widens an unrelated allowlist.
  ArtifactDelegation = Data.define(:service_id, :artifact, :scope)

  # The attributable result of one decision.
  Receipt = Data.define(:sequence, :actor, :action, :target, :plan_id, :plan_version, :permitted, :reason,
    :track)

  # The engine that exercises the model. Every decision appends one receipt.
  class Engine
    def initialize(project_merge_mode: "off", policy_scoped_opt_in: false, holds: [], clock: -> { Time.now })
      @project_merge_mode = project_merge_mode
      @policy_scoped_opt_in = policy_scoped_opt_in
      @holds = holds
      @clock = clock
      @plans = {}
      @grants = []
      @policy = Policy.new(routine_endpoint: "off", security_endpoint: "off")
      @tightened_tracks = []
      @services = {}
      @consumers = Hash.new { |hash, key| hash[key] = [] }
      @image_allowlists = {}
      @artifact_delegations = []
      @fences = {}
      @leases = {}
      @journal = []
      @receipts = []
      @admitted_consumers = []
      @cancelled_consumers = []
    end

    # project_merge_mode: the project's ordinary merge mode. The model never
    # changes it: an upgrade-scoped delegation must not silently move a
    # project to "all".
    attr_reader :receipts, :plans, :grants, :policy, :services, :consumers, :fences, :leases,
      :image_allowlists, :artifact_delegations, :admitted_consumers, :cancelled_consumers,
      :project_merge_mode

    # Whether the project recorded an explicit policy-scoped merge opt-in.
    def policy_scoped_opt_in? = @policy_scoped_opt_in

    # Whether an ordinary pull request may merge. A policy-scoped delegation
    # never widens this.
    def ordinary_merge_permitted? = @project_merge_mode != "off"

    def opt_in_policy_scoped!
      @policy_scoped_opt_in = true
    end

    def enroll_plan(id:, track:, endpoint:, target_kind:, target_id:, target_account_id:, scope: [],
      version: 1, advisory_verified: false, classification_source: "advisory", enrolled: true)
      @plans[id] = Plan.new(id:, version:, track:, endpoint:, target_kind:, target_id:, target_account_id:,
        scope:, advisory_verified:, classification_source:, enrolled:)
    end

    def set_policy(routine: nil, security: nil)
      @policy = Policy.new(routine_endpoint: routine || @policy.routine_endpoint,
        security_endpoint: security || @policy.security_endpoint)
    end

    # Tightening the policy blocks further unstarted mutations.
    def tighten_policy(track:, endpoint:)
      set_policy(**(track.to_s == "security" ? { security: endpoint } : { routine: endpoint }))
      @tightened_tracks << track.to_s
    end

    def grant!(plan_id:, plan_version:, track:, endpoint:, scope:, source: "policy_scoped")
      grant = Grant.new(plan_id:, plan_version:, track:, endpoint:, scope:, source:, revoked_at: nil)
      @grants << grant
      grant
    end

    def revoke_grants!(plan_id:)
      @grants.map! do |grant|
        grant.plan_id == plan_id && grant.revoked_at.nil? ? grant.with(revoked_at: @clock.call) : grant
      end
    end

    # A changed input invalidates the plan version and its evidence.
    def advance_plan!(plan_id:)
      plan = @plans.fetch(plan_id)
      @plans[plan_id] = plan.with(version: plan.version + 1, advisory_verified: false)
    end

    def register_service(id:, owner_account_id:, image: "postgres:16")
      @services[id] = Service.new(id:, owner_account_id:, image:)
    end

    def register_consumer(service_id:, project_id:, consent:)
      @consumers[service_id] << Consumer.new(project_id:, consent:)
    end

    # The image allowlist the service owner's account holds today.
    def set_image_allowlist(account_id:, images:)
      @image_allowlists[account_id] = images
    end

    # An exact, service-scoped artifact approval issued by the owner.
    def delegate_artifact!(service_id:, artifact:, scope: "service")
      delegation = ArtifactDelegation.new(service_id:, artifact:, scope:)
      @artifact_delegations << delegation
      delegation
    end

    def fence!(service_id:)
      @fences[service_id] = Fence.new(service_id:, epoch: current_epoch(service_id) + 1, released: false)
    end

    def release_fence!(service_id:)
      fence = @fences.fetch(service_id)
      @fences[service_id] = fence.with(released: true)
    end

    def lease!(resource_id:, plan_id:, expires_at:)
      @leases[resource_id] = Lease.new(resource_id:, plan_id:, expires_at:)
    end

    def journal!(resource_id:, kind: "reconcile", reconciled: true)
      @journal << JournalEntry.new(resource_id:, kind:, reconciled:)
    end

    # The authority decision for one mutating step.
    def authorize_mutation(actor:, action:, plan_id:, plan_version: nil, target_id: nil)
      plan = @plans[plan_id]
      reason = mutation_reason(actor:, action:, plan:, plan_version:, target_id:)
      record(actor:, action:, target: target_id || plan&.target_id, plan:, reason:)
    end

    # The authority decision for a shared-service mutation.
    def authorize_shared_mutation(actor:, service_id:, plan_id:)
      plan = @plans[plan_id]
      reason = shared_mutation_reason(actor:, service: @services[service_id], plan:)
      record(actor:, action: :adopt_service, target: service_id, plan:, reason:)
    end

    # The authority decision for a qualified isolated migration of only the
    # consenting consumers of a shared service.
    def authorize_isolated_migration(actor:, service_id:, plan_id:)
      plan = @plans[plan_id]
      reason = isolated_migration_reason(actor:, service: @services[service_id], plan:)
      record(actor:, action: :isolate_consumers, target: service_id, plan:, reason:)
    end

    # The authority decision for reading an account's upgrade inventory.
    def authorize_inventory(actor:, account_id:)
      reason = inventory_reason(actor:, account_id:)
      record(actor:, action: :discover, target: account_id, plan: nil, reason:)
    end

    # The authority decision for adopting a service image.
    def authorize_image_adoption(actor:, service_id:, image:, plan_id:)
      plan = @plans[plan_id]
      reason = image_reason(actor:, service: @services[service_id], image:, plan:)
      record(actor:, action: :adopt_image, target: service_id, plan:, reason:)
    end

    # The containment and recovery actions an in-flight operation may still
    # perform after a revocation.
    def authorize_containment(actor:, action:, plan_id:)
      plan = @plans[plan_id]
      reason = containment_reason(actor:, action:, plan:)
      record(actor:, action:, target: plan&.target_id, plan:, reason:)
    end

    # Fence-aware actors may not admit a new consumer behind an active fence.
    def provision(service_id:, actor:)
      fence_decision(action: :provision, service_id:, actor:)
    end

    def claim(service_id:, actor:)
      fence_decision(action: :claim, service_id:, actor:)
    end

    def bind(service_id:, actor:)
      fence_decision(action: :bind, service_id:, actor:)
    end

    # Bounded drain waiting never cancels a consumer and never admits a new
    # one behind the fence.
    def drain(service_id:)
      fence = @fences[service_id]
      reason = fence&.active? ? :bounded_wait : :fence_not_acquired
      record(actor: "drainer", action: :drain, target: service_id, plan: nil, reason:)
    end

    # The janitor decision for one upgrade resource.
    def cleanup(resource_id:)
      reason = cleanup_reason(resource_id:)
      record(actor: "janitor", action: :cleanup, target: resource_id, plan: nil, reason:)
    end

    # The reconciliation decision that establishes whether the fence is
    # enforced by every participating actor.
    def reconcile_fence(service_id:, participants:)
      unobservable = participants.reject(&:honors_fence?)
      reason = unobservable.empty? ? nil : :fence_enforcement_unestablished
      record(actor: "reconciler", action: :reconcile, target: service_id, plan: nil, reason:)
    end

    private

    attr_reader :clock

    def current_epoch(service_id)
      @fences[service_id]&.epoch.to_i
    end

    def mutation_reason(actor:, action:, plan:, plan_version:, target_id:)
      return :plan_not_found unless plan
      return :scope_not_enrolled unless plan.enrolled
      return :plan_version_stale if plan_version && plan_version != plan.version
      return :policy_tightened if @tightened_tracks.include?(plan.track)
      return :endpoint_not_selected unless endpoint_selected?(action, plan.track)
      return :human_only_hold if hold? && %i[merge adopt].include?(action)
      return :label_not_trusted unless actor.trusted

      classification = classification_reason(plan:)
      return classification if classification

      delegation = grant_reason(action:, plan:, target_id:)
      return delegation if delegation

      scope_reason(actor:, plan:)
    end

    def endpoint_selected?(action, track)
      required = REQUIRED_ENDPOINT.fetch(action, "adopt")
      ENDPOINT_ORDER.index(@policy.endpoint_for(track)).to_i >= ENDPOINT_ORDER.index(required).to_i
    end

    def hold?
      @holds.any?
    end

    def grant_reason(action:, plan:, target_id:)
      return nil unless %i[merge adopt].include?(action)

      grant = @grants.find { |candidate| candidate.plan_id == plan.id && candidate.track == plan.track }
      return :policy_scoped_grant_required unless grant
      return :authority_revoked if grant.revoked?
      return :grant_version_stale if grant.plan_version != plan.version
      return :grant_endpoint_insufficient if ENDPOINT_ORDER.index(grant.endpoint).to_i <
        ENDPOINT_ORDER.index(REQUIRED_ENDPOINT.fetch(action)).to_i
      return :grant_scope_mismatch unless grant.scope.include?(target_id || plan.target_id)
      return :merge_off_policy if action == :merge && !@policy_scoped_opt_in

      nil
    end

    def classification_reason(plan:)
      return nil unless plan.security?
      return :security_classification_unverified unless plan.classification_source == "advisory"
      return :security_evidence_invalidated unless plan.advisory_verified

      nil
    end

    def scope_reason(actor:, plan:)
      return :platform_authority_required if plan.platform_target? && !actor.platform_operator?
      return :cross_account_scope_denied if !plan.target_account_id.nil? &&
        plan.target_account_id != actor.account_id && !actor.platform_operator?

      nil
    end

    def shared_mutation_reason(actor:, service:, plan:)
      return :service_not_found unless service
      return :service_owner_authority_required unless service.owner_account_id == actor.account_id
      return :endpoint_not_selected unless endpoint_selected?(:adopt, plan.track)

      classification = classification_reason(plan:)
      return classification if classification

      delegation = grant_reason(action: :adopt, plan:, target_id: service.id)
      return delegation if delegation

      consumer_veto(service.id)
    end

    def consumer_veto(service_id)
      consumers = @consumers[service_id]
      return :opted_out_consumer if consumers.any? { |consumer| consumer.consent == :opted_out }
      return :unknown_consumer if consumers.any? { |consumer| consumer.consent == :unknown }

      nil
    end

    def isolated_migration_reason(actor:, service:, plan:)
      return :service_not_found unless service
      return :service_owner_authority_required unless service.owner_account_id == actor.account_id
      return :endpoint_not_selected unless endpoint_selected?(:adopt, plan.track)
      return :no_consenting_consumer unless consenting?(service.id)

      delegation = grant_reason(action: :adopt, plan:, target_id: service.id)
      return delegation if delegation

      nil
    end

    def consenting?(service_id)
      @consumers[service_id].any? { |consumer| consumer.consent == :opted_in }
    end

    def inventory_reason(actor:, account_id:)
      return :cross_account_inventory_denied if actor.tenant_owner? && account_id != actor.account_id
      return :cross_account_inventory_denied if actor.platform_operator? && !account_id.nil? &&
        account_id != "platform"

      nil
    end

    def image_reason(actor:, service:, image:, plan:)
      return :service_not_found unless service
      return :service_owner_authority_required unless service.owner_account_id == actor.account_id
      return :endpoint_not_selected unless endpoint_selected?(:adopt, plan.track)

      delegation = grant_reason(action: :adopt, plan:, target_id: service.id)
      return delegation if delegation

      return nil if @image_allowlists.fetch(service.owner_account_id, []).include?(image)
      return nil if artifact_delegated?(service.id, image)

      :image_not_allowed
    end

    def artifact_delegated?(service_id, image)
      @artifact_delegations.any? do |delegation|
        delegation.service_id == service_id && delegation.artifact == image && delegation.scope == "service"
      end
    end

    # Containment and recovery stay available after a revocation: they are
    # the already authorized actions of an in-flight operation, and they never
    # widen the operation's scope.
    def containment_reason(actor:, action:, plan:)
      return :plan_not_found unless plan
      return :containment_not_authorized unless %i[contain recover].include?(action)
      return :label_not_trusted unless actor.trusted

      nil
    end

    def fence_reason(service_id:, actor:)
      fence = @fences[service_id]
      return nil unless fence&.active?
      return :fence_protocol_unknown unless actor.honors_fence?

      :fence_active
    end

    def fence_decision(action:, service_id:, actor:)
      reason = fence_reason(service_id:, actor:)
      @admitted_consumers << service_id if action == :bind && reason.nil?
      record(actor:, action:, target: service_id, plan: nil, reason:)
    end

    def cleanup_reason(resource_id:)
      lease = @leases[resource_id]
      return nil unless lease
      return :lease_held if lease.expires_at > @clock.call
      return :journal_reconciliation_required unless reconciled?(resource_id)

      nil
    end

    def reconciled?(resource_id)
      @journal.any? { |entry| entry.resource_id == resource_id && entry.reconciled }
    end

    def record(actor:, action:, target:, plan:, reason:)
      receipt = Receipt.new(sequence: @receipts.length + 1, actor: actor_id(actor), action:, target:, plan_id: plan&.id,
        plan_version: plan&.version, permitted: reason.nil?, reason:, track: plan&.track)
      @receipts << receipt
      receipt
    end

    def actor_id(actor)
      actor.respond_to?(:id) ? actor.id : actor.to_s
    end
  end
end
