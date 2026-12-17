---
parent: PAID
prefix: PROJECT-PUBLICATION
---

# Low-Level Design: Project Publication Tokens

## Purpose

Project owners and administrators need a narrowly scoped bearer credential for
repository workflows that ask Paid to publish an issue or pull-request proposal
through Paid's configured GitHub credential. The workflow never receives the
GitHub credential or App private key.

## Design

A token is bound at issuance to one account, project, and immutable snapshot of
the project's publication-target repository (`Project#pr_target_repository`):
the repository Paid actually publishes issues and pull requests into, which is
the project's own full name for own-repository projects. The server derives all
publication authority from that binding; request project or repository fields
cannot widen it. Retargeting a project does not retarget issued tokens.

Issuance is refused while the project targets an upstream repository
(`Project#upstream_pr_target?`). Paid holds no trusted write access there —
`Project::UpstreamAutomation` gates every upstream-side write — so no
publication token may span authority the server itself refuses to exercise. A
project that enters upstream mode after issuance keeps its already-snapshotted
tokens; the publication endpoint applies current project policy at request
time.

Future expiry is validated in the model at issuance, so both creation and
rotation refuse a credential that is already expired before any show-once
secret is handed out. `rotate!` keeps its `ArgumentError` guard so a rotation
request with a past expiry fails before the current secret is revoked.

Rotation accepts the rotating actor and attributes the replacement credential
to that actor, so audit history can distinguish the original issuer from the
operator that performed the rotation. Rotation is refused for a revoked
credential: revocation is a deliberate operator decision, so rotation never
restores authority that was already withdrawn. Re-issuance after a revocation
goes through creation instead.

Rotation holds a row lock on the credential for its whole transaction, so the
rotation guard reads committed state rather than the caller's stale copy. Two
overlapping rotations therefore produce one replacement: the second rotation
observes the revocation the first one committed and is refused, instead of
minting a second active bearer secret.

Secrets are shown only at creation or rotation. Persistent state contains a
SHA-256 digest, a non-secret public identifier, scopes, lifecycle timestamps,
and creator attribution. Tokens support expiry, revocation, and rotation.
Scopes are limited to issue and pull-request publication; they do not grant
merge, settings, secret, branch, or cross-project authority.

The publication endpoint must authenticate the token, apply the current project
policy, bound untrusted proposal fields, use the project GitHub client, and
persist a request-key receipt before returning canonical GitHub links. A retry
with the same request key and equivalent payload returns that receipt; a
conflicting reuse is rejected. PR publication must preserve normal GitHub
head-bound CI and protections.

## Decisions & Alternatives

| Decision | Rationale | Alternative |
| --- | --- | --- |
| Store a digest, not encrypted plaintext | Bearer secrets need only be matched after issuance. | Recoverable encrypted secrets increase disclosure risk. |
| Snapshot repository authority | A project configuration edit must not silently broaden a copied token. | Dynamically reading the project repository would repoint existing authority. |
| Snapshot the publication target (`pr_target_repository`) | Token authority must name the repository Paid publishes into, not merely the project's own fork. | Snapshot `full_name`, which names the wrong repository for upstream-mode projects. |
| Refuse issuance in upstream mode | Paid has no trusted write access to the upstream repository, so a token must not span that authority. | Snapshot the upstream repository and defer the policy decision to the not-yet-built endpoint. |
| Validate future expiry on create in the model | Creation and rotation must agree that a dead-on-arrival credential is never issued. | Rely on each issuance path to pre-validate, letting the paths drift. |
| Accept the rotating actor on rotation | Audit history must distinguish the original issuer from the operator performing the rotation. | Always inherit the original creator, conflating issuance with rotation. |
| Refuse rotation of a revoked credential | Revocation is a deliberate operator decision; rotation must not restore withdrawn authority. | Let rotation re-issue from a revoked credential, silently reinstating access. |
| Rotate under a row lock | Two overlapping rotations must not both mint a replacement, or one rotation leaves two active bearer secrets. | Revoke and re-create without a lock, leaving the replacement count to the race. |
