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

A token is bound at issuance to one account, project, and immutable repository
full-name snapshot. The server derives all publication authority from that
binding; request project or repository fields cannot widen it. Retargeting a
project does not retarget issued tokens.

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
