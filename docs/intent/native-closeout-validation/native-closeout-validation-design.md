---
parent: PAID
prefix: NATIVE-CLOSEOUT-VALIDATION
---

# Native closeout dependency environments

## Purpose

Admitted merged-revision acceptance checks can reuse registered dependencies
without rebuilding a locked native toolchain. Prepared dependencies do not
establish source acceptance or grant another execution attempt.

## Contract

The default-off `prepared_closeout_dependencies` project flag permits this
selection only for synthetic merged-revision closeout verification runs. The
existing enrollment, reviewed criterion/recipe mapping, source-PR merge,
automatic phase authority, budget, main queue and physical admission remain
authoritative. Live measurements and other goals retain their existing paths.

Selection uses the existing AgentImage/build registration and dependency
manifest. The supported public pilot is `viamin/paid` on a compatible local
Docker backend; other repositories, remote backends and incompatible
architectures are unavailable. Resolving inputs through the project's GitHub
client binds every dependency input to the immutable merged target. The image
build's source revision may differ only when the full manifest matches.

A run records its image snapshot and the run, mapping revision, criterion,
recipe version/digest, source PR, merged target, host and dependency key.
Subsequent provisioning and checkout verification recheck this identity and
current mapping/feature authority. Revocation, changed inputs, selection drift,
an unavailable image or unsupported environment fail closed; an enabled
prepared requirement never silently selects an ordinary image or rebuilds it.

After the normal pinned clone, verify actual image identity, nonroot execution,
manifest inputs and frozen bundle, then load the pinned Temporal native bridge,
SQL parser and harness inside the isolated environment. A failed prerequisite
is unavailable setup evidence and prevents the recipe. The normal evidence
envelope retains selected identities, capability outcome, command result and
cleanup; only the independent full-source audit decides criterion acceptance.

The native command receives frozen Bundler settings. Selection and validation
perform no dependency installation, image preparation, source/worker adoption,
retry reset or global project-image update. Disabling the flag invalidates an
already pinned prepared selection rather than substituting another environment.

## Decisions and alternatives

| Decision | Rationale | Alternative |
| --- | --- | --- |
| Reuse registry, manifest, provisioning and verifier | Keep one image trust boundary and one scheduler | A separate native image/build lifecycle duplicates authority and cleanup |
| Pin a run-specific environment | Preserve immutable target/recipe and failure history | A mutable project image can reinterpret queued checks |
| Report setup as unavailable | A prepared capability failure is not an executed acceptance check | Compiling or substituting silently obscures the tested environment |

## References

- [Container runtime](../container-runtime/container-runtime-design.md)
- [Staged closeout adoption](../staged-closeout-adoption/staged-closeout-adoption-design.md)
- [Requirements](native-closeout-validation-specs.md)
- Tracking issue: viamin/paid#6397
