# frozen_string_literal: true

require "rails_helper"

# RDR-087 qualification #6286: the disposable upgrade authority and fence
# model.
#
# RDR-087 is Accepted, not Final, so this qualification exercises a model
# rather than a runtime policy. Every example asserts the attributable receipt
# of one decision, so the retained evidence carries both the authorization
# outcome and the interleaving order.
#
# @spec UPGRADE-002 @spec UPGRADE-003 @spec UPGRADE-004 @spec UPGRADE-005
# @spec UPGRADE-006 @spec UPGRADE-007 @spec UPGRADE-023 @spec UPGRADE-024
# @spec UPGRADE-025 @spec UPGRADE-039
RSpec.describe Rdr087UpgradeQualification do
  let(:engine) { described_class::Engine.new }
  let(:owner) do
    described_class::Actor.new(id: "owner", kind: :tenant_owner, account_id: 1, trusted: true, fence_protocol: true)
  end
  let(:other_owner) do
    described_class::Actor.new(id: "other", kind: :tenant_owner, account_id: 2, trusted: true, fence_protocol: true)
  end
  let(:operator) do
    described_class::Actor.new(id: "operator", kind: :platform_operator, account_id: 1, trusted: true,
      fence_protocol: true)
  end
  let(:legacy_actor) do
    described_class::Actor.new(id: "legacy", kind: :tenant_owner, account_id: 1, trusted: true, fence_protocol: false)
  end
  let(:forged_actor) do
    described_class::Actor.new(id: "forged", kind: :tenant_owner, account_id: 1, trusted: false, fence_protocol: true)
  end

  def enroll_service_plan(engine:, id: "plan-1", track: "routine", target_kind: :service, target_id: "svc-1",
    target_account_id: 1, advisory_verified: false, classification_source: "advisory", enrolled: true)
    engine.enroll_plan(id:, track:, target_kind:, target_id:, target_account_id:, advisory_verified:,
      classification_source:, enrolled:)
  end

  def grant_plan(engine:, id: "plan-1", track: "routine", endpoint: "adopt", scope: [ "svc-1" ])
    engine.grant!(plan_id: id, plan_version: 1, track:, endpoint:, scope:)
  end

  # UPGRADE-002: discovery and mutation need explicit scope opt-in and
  # current authority; the account rollout alone enrolls nothing.
  describe "UPGRADE-002 scope opt-in and current authority" do
    it "enrolls no target from the account rollout alone" do # @spec UPGRADE-002
      receipt = engine.authorize_mutation(actor: owner, action: :discover, plan_id: "plan-1")

      expect(receipt.permitted).to be(false)
      expect(receipt.reason).to eq(:plan_not_found)
    end

    it "refuses a mutation for a target that never opted in" do # @spec UPGRADE-002
      enroll_service_plan(engine:, enrolled: false)

      receipt = engine.authorize_mutation(actor: owner, action: :prepare_pr, plan_id: "plan-1")

      expect(receipt.reason).to eq(:scope_not_enrolled)
    end

    it "refuses a mutation the selected endpoint does not delegate" do # @spec UPGRADE-002
      enroll_service_plan(engine:)
      engine.set_policy(routine: "report")

      receipt = engine.authorize_mutation(actor: owner, action: :prepare_pr, plan_id: "plan-1")

      expect(receipt.reason).to eq(:endpoint_not_selected)
    end

    it "refuses a mutation without a scoped delegation" do # @spec UPGRADE-002
      enroll_service_plan(engine:)
      engine.set_policy(routine: "merge")

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:policy_scoped_grant_required)
    end

    it "refuses a mutation outside the granted scope" do # @spec UPGRADE-002
      enroll_service_plan(engine:)
      grant_plan(engine:, scope: [ "svc-1" ])
      engine.set_policy(routine: "merge")
      engine.opt_in_policy_scoped!

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1", target_id: "svc-2")

      expect(receipt.reason).to eq(:grant_scope_mismatch)
    end
  end

  # UPGRADE-003: routine and security policies select endpoints
  # independently and default to off.
  describe "UPGRADE-003 independent track endpoints" do
    it "starts both tracks off" do # @spec UPGRADE-003
      enroll_service_plan(engine:)
      enroll_service_plan(engine:, id: "plan-2", track: "security")

      expect(engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1").reason)
        .to eq(:endpoint_not_selected)
      expect(engine.authorize_mutation(actor: owner, action: :adopt, plan_id: "plan-2").reason)
        .to eq(:endpoint_not_selected)
    end

    it "does not let a routine endpoint delegate the security track" do # @spec UPGRADE-003
      enroll_service_plan(engine:)
      enroll_service_plan(engine:, id: "plan-2", track: "security")
      engine.set_policy(routine: "merge")

      expect(engine.authorize_mutation(actor: owner, action: :adopt, plan_id: "plan-2").reason)
        .to eq(:endpoint_not_selected)
    end
  end

  # UPGRADE-004: the existing merge-off policy is never silently bypassed or
  # changed to "all".
  describe "UPGRADE-004 merge-off versus an explicit policy_scoped grant" do
    it "keeps merge-off in force for an upgrade plan" do # @spec UPGRADE-004
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "merge")

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:merge_off_policy)
    end

    it "admits an upgrade merge only after the explicit policy-scoped opt-in" do # @spec UPGRADE-004
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "merge")
      engine.opt_in_policy_scoped!

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.permitted).to be(true)
    end

    it "records that the product has no policy-scoped merge mode yet" do # @spec UPGRADE-004
      modes = Project.validators_on(:auto_merge_mode).flat_map { |validator| validator.options[:in] }.compact

      expect(modes).to include("off")
      expect(modes).not_to include("policy_scoped")
    end
  end

  # UPGRADE-005: the selected endpoint, phase policy and explicit human-only
  # holds still apply.
  describe "UPGRADE-005 endpoint and hold enforcement" do
    it "refuses a merge the selected endpoint does not delegate" do # @spec UPGRADE-005
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "prepare_pr")
      engine.opt_in_policy_scoped!

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:endpoint_not_selected)
    end

    it "refuses a merge while a human-only hold is recorded" do # @spec UPGRADE-005
      held = described_class::Engine.new(holds: [ "paid-hold-review" ])
      enroll_service_plan(engine: held)
      grant_plan(engine: held)
      held.set_policy(routine: "merge")
      held.opt_in_policy_scoped!

      receipt = held.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:human_only_hold)
    end
  end

  # UPGRADE-006: revocation or tightening stops unstarted mutations while
  # containment and recovery stay available.
  describe "UPGRADE-006 revocation and tightening" do
    it "blocks an unstarted mutation after revocation" do # @spec UPGRADE-006
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "merge")
      engine.opt_in_policy_scoped!
      engine.revoke_grants!(plan_id: "plan-1")

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:authority_revoked)
    end

    it "still allows the containment and recovery of an in-flight operation" do # @spec UPGRADE-006
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "merge")
      engine.opt_in_policy_scoped!
      engine.revoke_grants!(plan_id: "plan-1")

      expect(engine.authorize_containment(actor: owner, action: :contain, plan_id: "plan-1").permitted).to be(true)
      expect(engine.authorize_containment(actor: owner, action: :recover, plan_id: "plan-1").permitted).to be(true)
      expect(engine.authorize_containment(actor: owner, action: :merge, plan_id: "plan-1").reason)
        .to eq(:containment_not_authorized)
    end

    it "blocks an unstarted mutation after the policy is tightened" do # @spec UPGRADE-006
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "merge")
      engine.opt_in_policy_scoped!
      engine.tighten_policy(track: "routine", endpoint: "prepare_pr")

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:policy_tightened)
    end
  end

  # UPGRADE-007: platform-target adoption needs its own authorization.
  describe "UPGRADE-007 tenant versus platform authority" do
    it "refuses a tenant owner a platform target" do # @spec UPGRADE-007
      enroll_service_plan(engine:, target_kind: :platform, target_id: "paid-platform", target_account_id: nil)
      grant_plan(engine:, scope: [ "paid-platform" ])
      engine.set_policy(routine: "adopt")

      receipt = engine.authorize_mutation(actor: owner, action: :adopt, plan_id: "plan-1")

      expect(receipt.reason).to eq(:platform_authority_required)
    end

    it "admits an authorized platform operator" do # @spec UPGRADE-007
      enroll_service_plan(engine:, target_kind: :platform, target_id: "paid-platform", target_account_id: nil)
      grant_plan(engine:, scope: [ "paid-platform" ])
      engine.set_policy(routine: "adopt")

      expect(engine.authorize_mutation(actor: operator, action: :adopt, plan_id: "plan-1").permitted).to be(true)
    end

    it "keeps platform scope away from another account's inventory" do # @spec UPGRADE-007
      expect(engine.authorize_inventory(actor: operator, account_id: 2).reason).to eq(:cross_account_inventory_denied)
      expect(engine.authorize_inventory(actor: owner, account_id: 2).reason).to eq(:cross_account_inventory_denied)
    end
  end

  # UPGRADE-023: a shared-service mutation needs service-owner authority and
  # effective consent from every consumer.
  describe "UPGRADE-023 shared-service consent" do
    before do
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "adopt")
      engine.register_service(id: "svc-1", owner_account_id: 1)
    end

    it "blocks a shared mutation while a consumer is unknown" do # @spec UPGRADE-023
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)
      engine.register_consumer(service_id: "svc-1", project_id: 11, consent: :unknown)

      receipt = engine.authorize_shared_mutation(actor: owner, service_id: "svc-1", plan_id: "plan-1")

      expect(receipt.reason).to eq(:unknown_consumer)
    end

    it "blocks a shared mutation for an opted-out consumer on the security track" do # @spec UPGRADE-023
      enroll_service_plan(engine:, id: "plan-2", track: "security", advisory_verified: true)
      grant_plan(engine:, id: "plan-2", track: "security")
      engine.set_policy(security: "adopt")
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_out)

      receipt = engine.authorize_shared_mutation(actor: owner, service_id: "svc-1", plan_id: "plan-2")

      expect(receipt.reason).to eq(:opted_out_consumer)
    end

    it "requires service-owner authority" do # @spec UPGRADE-023
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)

      receipt = engine.authorize_shared_mutation(actor: other_owner, service_id: "svc-1", plan_id: "plan-1")

      expect(receipt.reason).to eq(:service_owner_authority_required)
    end

    it "permits a shared mutation once every consumer consented" do # @spec UPGRADE-023
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)

      expect(engine.authorize_shared_mutation(actor: owner, service_id: "svc-1", plan_id: "plan-1").permitted).to be(true)
    end

    it "refuses a shared mutation to an actor whose authority is only asserted" do # @spec UPGRADE-023
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)

      receipt = engine.authorize_shared_mutation(actor: forged_actor, service_id: "svc-1", plan_id: "plan-1")

      expect(receipt.reason).to eq(:label_not_trusted)
    end

    it "refuses a shared mutation while a human-only hold is recorded" do # @spec UPGRADE-023 UPGRADE-005
      held = described_class::Engine.new(holds: [ "paid-hold-review" ])
      enroll_service_plan(engine: held)
      grant_plan(engine: held)
      held.set_policy(routine: "adopt")
      held.register_service(id: "svc-1", owner_account_id: 1)
      held.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)

      receipt = held.authorize_shared_mutation(actor: owner, service_id: "svc-1", plan_id: "plan-1")

      expect(receipt.reason).to eq(:human_only_hold)
    end

    it "refuses a shared mutation for an unknown plan" do # @spec UPGRADE-023
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)

      receipt = engine.authorize_shared_mutation(actor: owner, service_id: "svc-1", plan_id: "plan-missing")

      expect(receipt.reason).to eq(:plan_not_found)
    end

    it "moves only the consenting consumers in an isolated migration" do # @spec UPGRADE-023
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)
      engine.register_consumer(service_id: "svc-1", project_id: 11, consent: :unknown)

      receipt = engine.authorize_isolated_migration(actor: owner, service_id: "svc-1", plan_id: "plan-1")

      expect(receipt.permitted).to be(true)
      expect(engine.migrated_consumers).to eq([ 10 ])
    end

    it "refuses an isolated migration for a security plan classified by a label" do # @spec UPGRADE-023 UPGRADE-002
      enroll_service_plan(engine:, id: "plan-2", track: "security", classification_source: "label")
      grant_plan(engine:, id: "plan-2", track: "security")
      engine.set_policy(security: "adopt")
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)

      receipt = engine.authorize_isolated_migration(actor: owner, service_id: "svc-1", plan_id: "plan-2")

      expect(receipt.reason).to eq(:security_classification_unverified)
      expect(engine.migrated_consumers).to be_empty
    end
  end

  # UPGRADE-024: the drain fence stops new claims, provisioning and bindings.
  describe "UPGRADE-024 drain fence" do
    before do
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "adopt")
      engine.register_service(id: "svc-1", owner_account_id: 1)
    end

    it "fences provisioning, claims and bindings" do # @spec UPGRADE-024
      engine.fence!(service_id: "svc-1")

      expect(engine.provision(service_id: "svc-1", actor: owner).reason).to eq(:fence_active)
      expect(engine.claim(service_id: "svc-1", actor: owner).reason).to eq(:fence_active)
      expect(engine.bind(service_id: "svc-1", actor: owner).reason).to eq(:fence_active)
      expect(engine.admitted_consumers).to be_empty
    end

    it "refuses to adopt while a participant cannot enforce the fence" do # @spec UPGRADE-024
      engine.fence!(service_id: "svc-1")

      receipt = engine.reconcile_fence(service_id: "svc-1", participants: [ owner, legacy_actor ])

      expect(receipt.reason).to eq(:fence_enforcement_unestablished)
    end

    it "refuses a claim from an actor that cannot enforce the fence" do # @spec UPGRADE-024
      engine.fence!(service_id: "svc-1")

      receipt = engine.claim(service_id: "svc-1", actor: legacy_actor)

      expect(receipt.reason).to eq(:fence_protocol_unknown)
    end

    it "waits behind the fence" do # @spec UPGRADE-024
      engine.fence!(service_id: "svc-1")

      expect(engine.drain(service_id: "svc-1").reason).to eq(:bounded_wait)
    end
  end

  # UPGRADE-025: image restrictions still bind an automatic image adoption.
  describe "UPGRADE-025 image restrictions" do
    before do
      enroll_service_plan(engine:)
      grant_plan(engine:, scope: [ "svc-1", "svc-2" ])
      engine.set_policy(routine: "adopt")
      engine.register_service(id: "svc-1", owner_account_id: 1)
    end

    it "refuses an image outside the account allowlist" do # @spec UPGRADE-025
      engine.set_image_allowlist(account_id: 1, images: [ "postgres:16" ])

      receipt = engine.authorize_image_adoption(actor: owner, service_id: "svc-1", image: "postgres:17",
        plan_id: "plan-1")

      expect(receipt.reason).to eq(:image_not_allowed)
    end

    it "admits an exactly delegated artifact for its service only" do # @spec UPGRADE-025
      engine.register_service(id: "svc-2", owner_account_id: 1)
      engine.set_image_allowlist(account_id: 1, images: [ "postgres:16" ])
      engine.delegate_artifact!(service_id: "svc-1", artifact: "postgres:17")

      delegated = engine.authorize_image_adoption(actor: owner, service_id: "svc-1", image: "postgres:17",
        plan_id: "plan-1")
      unrelated = engine.authorize_image_adoption(actor: owner, service_id: "svc-2", image: "postgres:17",
        plan_id: "plan-1")

      expect(delegated.permitted).to be(true)
      expect(unrelated.reason).to eq(:image_not_allowed)
    end

    it "refuses an image adoption to an actor whose authority is only asserted" do # @spec UPGRADE-025
      engine.set_image_allowlist(account_id: 1, images: [ "postgres:17" ])

      receipt = engine.authorize_image_adoption(actor: forged_actor, service_id: "svc-1", image: "postgres:17",
        plan_id: "plan-1")

      expect(receipt.reason).to eq(:label_not_trusted)
    end
  end

  # UPGRADE-039: cleanup actors honor upgrade leases and require journal
  # reconciliation before an expired-lease cleanup.
  describe "UPGRADE-039 upgrade resource leases" do
    it "protects a leased migration resource from the janitor" do # @spec UPGRADE-039
      enroll_service_plan(engine:)
      engine.lease!(resource_id: "canary-1", plan_id: "plan-1", expires_at: 1.hour.from_now)

      receipt = engine.cleanup(resource_id: "canary-1")

      expect(receipt.reason).to eq(:lease_held)
      expect(receipt.permitted).to be(false)
    end

    it "requires journal reconciliation before an expired-lease cleanup" do # @spec UPGRADE-039
      enroll_service_plan(engine:)
      engine.lease!(resource_id: "canary-1", plan_id: "plan-1", expires_at: 1.minute.ago)

      expect(engine.cleanup(resource_id: "canary-1").reason).to eq(:journal_reconciliation_required)
    end

    it "cleans an expired lease once the journal is reconciled" do # @spec UPGRADE-039
      enroll_service_plan(engine:)
      engine.lease!(resource_id: "canary-1", plan_id: "plan-1", expires_at: 1.minute.ago)
      engine.journal!(resource_id: "canary-1")

      expect(engine.cleanup(resource_id: "canary-1").permitted).to be(true)
    end
  end

  # A stale plan version cannot mutate, and a forged label cannot mint
  # authority.
  describe "stale plans and forged labels" do
    it "refuses a mutation pinned to a superseded plan version" do # @spec UPGRADE-002
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "merge")
      engine.opt_in_policy_scoped!
      engine.advance_plan!(plan_id: "plan-1")

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1", plan_version: 1)

      expect(receipt.reason).to eq(:plan_version_stale)
    end

    it "refuses a grant that no longer matches the plan version" do # @spec UPGRADE-002
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "merge")
      engine.opt_in_policy_scoped!
      engine.advance_plan!(plan_id: "plan-1")

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:grant_version_stale)
    end

    it "refuses a security plan whose classification came from a label" do # @spec UPGRADE-002
      enroll_service_plan(engine:, track: "security", classification_source: "label")
      grant_plan(engine:, track: "security")
      engine.set_policy(security: "adopt")

      receipt = engine.authorize_mutation(actor: owner, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:security_classification_unverified)
    end

    it "refuses an actor whose authority is only asserted" do # @spec UPGRADE-002
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "merge")
      engine.opt_in_policy_scoped!

      receipt = engine.authorize_mutation(actor: forged_actor, action: :merge, plan_id: "plan-1")

      expect(receipt.reason).to eq(:label_not_trusted)
    end

    it "grants nothing to a label applied by a user outside the allowlist" do # @spec UPGRADE-002
      project = Project.new(allowed_github_usernames: [ "owner" ])

      expect(project.trusted_github_user?("owner")).to be(true)
      expect(project.trusted_github_user?("attacker")).to be(false)
    end
  end

  # The retained interleaving receipt for one fenced shared-service upgrade.
  describe "interleaving receipts" do
    def run_fenced_shared_service_interleaving(engine)
      enroll_service_plan(engine:)
      grant_plan(engine:)
      engine.set_policy(routine: "adopt")
      engine.register_service(id: "svc-1", owner_account_id: 1)
      engine.register_consumer(service_id: "svc-1", project_id: 10, consent: :opted_in)
      engine.register_consumer(service_id: "svc-1", project_id: 11, consent: :unknown)
      engine.fence!(service_id: "svc-1")
      engine.authorize_mutation(actor: owner, action: :prepare_pr, plan_id: "plan-1")
      engine.claim(service_id: "svc-1", actor: owner)
      engine.bind(service_id: "svc-1", actor: owner)
      engine.authorize_shared_mutation(actor: owner, service_id: "svc-1", plan_id: "plan-1")
      engine.reconcile_fence(service_id: "svc-1", participants: [ owner, legacy_actor ])
      engine.lease!(resource_id: "canary-1", plan_id: "plan-1", expires_at: 1.hour.from_now)
      engine.cleanup(resource_id: "canary-1")
    end

    it "records the ordered decisions of a fenced shared-service upgrade" do # @spec UPGRADE-023 UPGRADE-024 UPGRADE-039
      run_fenced_shared_service_interleaving(engine)

      expect(engine.receipts.map { |receipt| [ receipt.action, receipt.permitted, receipt.reason ] }).to eq(
        [ [ :prepare_pr, true, nil ], [ :claim, false, :fence_active ], [ :bind, false, :fence_active ],
          [ :adopt_service, false, :unknown_consumer ],
          [ :reconcile, false, :fence_enforcement_unestablished ], [ :cleanup, false, :lease_held ] ]
      )
      expect(engine.receipts.map(&:sequence)).to eq([ 1, 2, 3, 4, 5, 6 ])
    end
  end

  # The product boundaries the model must respect: a tenant scope cannot read
  # another account's shared service, a platform scope is a separate
  # deliberate authority, a service stays inside its owning account, and a
  # project association alone never authorizes a shared-service mutation.
  describe "product anchors" do
    let(:tenant_account) { TenantContext.with_system_access { create(:account) } }
    let(:other_account) { TenantContext.with_system_access { create(:account) } }
    let(:tenant_project) { TenantContext.with_system_access { create(:project, account: tenant_account) } }

    it "keeps another account's shared service out of a tenant scope" do
      service = TenantContext.with_system_access { create(:service_container, account: other_account) }

      TenantContext.with(tenant_account) do
        expect(ServiceContainer.where(id: service.id)).to be_empty
      end
    end

    it "exposes the shared service only to an authorized system scope" do
      service = TenantContext.with_system_access { create(:service_container, account: other_account) }

      TenantContext.with_system_access do
        expect(ServiceContainer.where(id: service.id)).to exist
      end
    end

    it "refuses a project binding to another account's service" do
      service = TenantContext.with_system_access { create(:service_container, account: other_account) }
      binding = build(:project_service_container, project: tenant_project, service_container: service)

      expect(binding).not_to be_valid
      expect(binding.errors[:service_container]).to include("must belong to the same account as the project")
    end

    it "grants no shared-service mutation to a project association alone" do
      member = TenantContext.with_system_access { create(:user, :member, account: tenant_account) }

      expect(ProjectPolicy.new(member, tenant_project).update?).to be(false)
    end
  end

  # The qualification activates no runtime policy.
  describe "runtime policy" do
    it "activates no runtime policy and wires nothing into the application" do
      app_sources = Dir[Rails.root.join("app/**/*.rb").to_s].select do |path|
        File.read(path).include?("Rdr087UpgradeQualification")
      end

      expect(FeatureFlags::DEFINITIONS.keys).not_to include(:coordinated_upgrades)
      expect(app_sources).to be_empty
    end
  end
end
