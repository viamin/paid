---
parent: PAID
prefix: RUNNER-PROVISIONING
---

# Low-Level Design: Explicit Runner Provisioning

## Purpose

Runner records express a user's choice of executable configuration. Credentials
and runners are separate: possession of an account-scoped credential does not
authorize creating a runner for any user.

## Decisions & Alternatives

| Decision | Alternatives | Rationale |
| --- | --- | --- |
| Start users with no runner | Seed a provider default | A visible runner must represent an explicit user choice. |
| Keep login and runner creation separate | Create a runner after OAuth callback | A successful login proves a credential was saved, not that the user wants to enable execution. |

## Behavior

Creation, project visits, settings visits, and resolution are read-only with
respect to runners and credentials. The API-key onboarding transaction and the
confirmed chat tool remain explicit setup paths. When a run has no eligible
runner, it is rejected with setup guidance rather than provisioning a fallback:
the UI alert tells the user to add or enable a runner and links to runner
management.

After a completed Runner Login, the authorized current user sees the saved
connection. If they do not own a subscription runner with the login's runner
key, the page offers the ordinary Add Runner form preselected to that key and
subscription authentication. Form submission remains the confirmation and the
runtime uses the saved account credential. An existing API-key runner does not
satisfy the offer. The user may decline setup and return to credential
management without creating a runner. If a compatible subscription runner
exists, the offer links to its management page. Login callbacks never create
runners.

Existing runners and credentials remain intact. Users may disable or discard
the final runner; the UI explains that agent runs cannot start until a runner
is enabled again.
