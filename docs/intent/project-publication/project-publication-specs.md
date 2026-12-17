# EARS Specs: Project Publication Tokens

- [x] **PROJECT-PUBLICATION-001** — When an authorized issuer creates a project publication token, the system SHALL show a fresh bearer secret once and persist only its digest, non-secret identifier, scoped authority, lifecycle data, and project repository snapshot.
- [x] **PROJECT-PUBLICATION-002** — When a project publication token is resolved, the system SHALL authorize only its active selected scopes and immutable account, project, and repository snapshot; a project repository change SHALL NOT retarget it.
- [x] **PROJECT-PUBLICATION-003** — When a project publication token is revoked, expired, or rotated, the system SHALL reject the old bearer secret, SHALL NOT restore revoked authority through rotation, and SHALL mint at most one replacement when rotations overlap.
- [ ] **PROJECT-PUBLICATION-004** — When a workflow submits an idempotent issue or PR proposal, the system SHALL publish it through the bound project's GitHub integration after current policy checks and return the canonical publication link without exposing GitHub credentials.
- [x] **PROJECT-PUBLICATION-005** — When a project publication token is issued for a project whose PRs target the configured upstream repository, the system SHALL refuse issuance.
- [x] **PROJECT-PUBLICATION-006** — When a project publication token would be created or rotated with an expiry at or before the current time, the system SHALL refuse the operation before persisting the credential or revoking the current secret.
- [x] **PROJECT-PUBLICATION-007** — When an actor rotates a project publication token, the system SHALL attribute the replacement credential to that actor.
