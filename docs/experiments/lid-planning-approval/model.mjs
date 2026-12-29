// Executable planning model, not an application service or an authorization source.
export function effectiveMode(setting, coverage, overlayAuthorized) {
  if (coverage === "disabled") return "disabled";
  return setting === "consolidated" && overlayAuthorized ? "consolidated" : "stage";
}

export function createPlan(identity) {
  return { ...identity, state: "pending", history: [] };
}

function sameIdentity(left, right) {
  return ["revision", "scope", "policy", "generation"].every((key) => left[key] === right[key]);
}

export function decide(plan, response) {
  if (!response.actorAuthorized || !sameIdentity(plan, response)) {
    throw new Error("Unauthorized or stale response");
  }
  const previous = plan.history.find((entry) => entry.request === response.request);
  if (previous) {
    if (previous.actor === response.actor && previous.action === response.action && sameIdentity(previous, response)) return plan;
    throw new Error("Conflicting idempotency key");
  }
  if (plan.state !== "pending" || !["approve", "reject"].includes(response.action)) {
    throw new Error("Decision no longer available");
  }
  return { ...plan, state: response.action === "approve" ? "approved" : "drafting",
    history: [...plan.history, { ...response }] };
}

export function revise(plan, identity, assessment) {
  // Editorial correspondence alone cannot satisfy the existing exact-head release gate.
  const state = assessment === "material" ? "pending" : "reassessment";
  return { ...plan, ...identity, generation: plan.generation + 1, state };
}

export function admit(plan, currentIdentity, otherGuardsPermit = true) {
  return plan.state === "approved" && sameIdentity(plan, currentIdentity) && otherGuardsPermit;
}
