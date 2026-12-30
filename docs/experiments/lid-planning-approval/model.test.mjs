import assert from "node:assert/strict";
import test from "node:test";
import { createPlan, decide, revise, admit, effectiveMode } from "./model.mjs";

const identity = { revision: "plan-a", scope: "project-1/work-1", policy: "policy-a", generation: 1 };
const response = { ...identity, actorAuthorized: true, actor: "member-1", request: "request-1", action: "approve" };

// Planning-model checks only; these do not certify application EARS coverage.
test("absent setting, disabled coverage and unreconciled stops preserve stages", () => {
  assert.equal(effectiveMode(undefined, "full", true), "stage");
  assert.equal(effectiveMode("consolidated", "disabled", true), "disabled");
  assert.equal(effectiveMode("consolidated", "full", false), "stage");
  assert.equal(effectiveMode("consolidated", "scoped", true), "consolidated");
});
test("pending and rejected plans cannot admit; rejection returns to drafting", () => {
  const plan = createPlan(identity);
  assert.equal(admit(plan, identity), false);
  const rejected = decide(plan, { ...response, action: "reject" });
  assert.equal(rejected.state, "drafting");
  assert.equal(admit(rejected, identity), false);
  assert.equal(rejected.history[0].action, "reject");
});
test("exact approval remains subject to other admission guards", () => {
  const approved = decide(createPlan(identity), response);
  assert.equal(admit(approved, identity), true);
  assert.equal(admit(approved, identity, false), false);
});
test("unauthorized, cross-scope, stale and policy-mismatched responses cannot approve", () => {
  for (const change of [{ actorAuthorized: false }, { scope: "project-2/work-1" },
    { revision: "old" }, { policy: "old" }, { generation: 0 }]) {
    assert.throws(() => decide(createPlan(identity), { ...response, ...change }));
  }
});
test("duplicate retry is idempotent; competing and conflicting responses lose", () => {
  const approved = decide(createPlan(identity), response);
  assert.deepEqual(decide(approved, response), approved);
  assert.throws(() => decide(approved, { ...response, action: "reject" }));
  assert.throws(() => decide(approved, { ...response, actor: "member-2" }));
  assert.throws(() => decide(approved, { ...response, request: "request-2", action: "reject" }));
});
test("rejection invalidates the response generation before resubmission", () => {
  const rejected = decide(createPlan(identity), { ...response, action: "reject" });
  assert.throws(() => decide(rejected, { ...response, request: "request-2" }));
  const replacement = revise(rejected, { ...identity, revision: "plan-b" }, "material");
  assert.equal(replacement.state, "pending");
});
test("identical-content resubmission increments generation and rejects old callbacks", () => {
  const rejected = decide(createPlan(identity), { ...response, action: "reject" });
  const replacement = revise(rejected, identity, "material");
  assert.equal(replacement.generation, 2);
  assert.throws(() => decide(replacement, { ...response, request: "request-2" }));
  const approved = decide(replacement, { ...response, generation: 2, request: "request-2" });
  assert.equal(admit(approved, { ...identity, generation: 2 }), true);
});
test("material, unknown, malformed and unavailable source assessments retain history and stop", () => {
  for (const assessment of ["material", "unknown", "malformed", null]) {
    const revised = revise(decide(createPlan(identity), response),
      { ...identity, revision: "plan-b" }, assessment);
    assert.equal(revised.state, assessment === "material" ? "pending" : "reassessment");
    assert.equal(admit(revised, { ...identity, revision: "plan-b", generation: 2 }), false);
    assert.equal(revised.history.length, 1);
    assert.throws(() => decide(revised, response));
    const currentResponse = { ...response, revision: "plan-b", generation: 2, request: "request-2" };
    if (assessment === "material") {
      const reapproved = decide(revised, currentResponse);
      assert.equal(admit(reapproved, currentResponse), true);
      assert.equal(reapproved.history.length, 2);
    } else {
      assert.throws(() => decide(revised, currentResponse));
    }
  }
});
test("editorial successor does not bypass exact-head feature approval", () => {
  const successor = revise(decide(createPlan(identity), response),
    { ...identity, revision: "plan-b" }, "editorial");
  assert.equal(successor.state, "reassessment");
  assert.equal(admit(successor, { ...identity, revision: "plan-b", generation: 2 }), false);
});
test("policy rollback and source drift block admission even before callbacks", () => {
  const approved = decide(createPlan(identity), response);
  assert.equal(admit(approved, { ...identity, policy: "policy-b" }), false);
  assert.equal(admit(approved, { ...identity, revision: "plan-b" }), false);
});
