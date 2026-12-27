# Chat Tool Confirmation Design

prefix: CHAT-TOOL-CONFIRMATION

Interactive chat can propose write tools, but the model must not be able to
self-authorize those mutations. Paid advertises write tools without their
`confirmed` argument, persists the proposed call as a pending chat message, and
injects `confirmed: true` only after a human approves the tool call.

Each pre-dispatch GitHub issue write tool (`create_issue`, `edit_issue`, and
`set_labels`) therefore owns a uniform execution guard: unconfirmed calls fail
before side effects, while approved chat resolutions and explicit MCP clients
that pass `confirmed: true` can proceed through normal Pundit authorization and
tool execution.

The shared `Tools::BaseTool` dispatch boundary validates a supplied `confirmed`
argument as a JSON boolean after authentication and declared authorization,
before entering the tool body. Strings, numbers, objects, arrays and explicit
null are invalid arguments. Boolean false and omitted arguments retain each
tool's existing refusal or preview behavior; only boolean true can satisfy a
tool's confirmation guard. This contract applies to chat and MCP dispatch, so
advertised schemas are not the only protection against malformed clients.

## Issue destinations

Before proposing `create_issue`, the chat assistant identifies the concrete
destination repository from the current and referenced project context. It uses
the current project only when the request clearly concerns that project; when
the request could concern more than one available project, it asks a concise
destination question instead of guessing. This ownership judgment is performed
by the chat model through `agent_harness`, not by keyword routing in a tool.

Once the assistant proposes an explicit `project_id`, the pending confirmation
snapshots that project's repository for the confirmation card. Approval
dispatches the persisted `project_id` unchanged only while the project still
names the snapshotted repository. The snapshot is enforced again at the tool
dispatch boundary immediately before GitHub I/O. If the repository changes,
Paid refreshes the pending confirmation with the new destination, records the
revoked approval in structured logs, and requires another approval. An unknown
or cross-account project is returned to the model as an invalid destination
without creating an approvable confirmation.
Normal tenant-scoped Pundit authorization and project policy are rechecked at
dispatch. The issue-created audit record binds the selected project ID and
repository to the resulting issue, so the confirmed destination is inspectable
after the write.

For a confirmed review run, `trigger_agent_run` derives the source PR number
from the selected pull-request issue in the authorized project. An ordinary
issue or missing PR is rejected before activation or run creation. Other goals
retain their existing source identity behavior.

## Auto-approve eligibility

The per-session "Auto-approve actions" toggle lets a session owner skip the
manual confirmation click for a scoped set of reversible write tools. Rather
than hardcoding tool names in the agent loop, each tool declares its own
`auto_approve_eligible?` (default `false`): `trigger_agent_run` and the GitHub
issue write tools (`create_issue`, `edit_issue`, `set_labels`) opt in because
their effects are reversible and scoped to a single repo or run, while
higher-blast-radius mutations — settings, memberships, API keys, and Change
Intent Records — keep RDR-028's manual-confirmation default. `confirmed` is
still injected by the loop on the human's behalf (exactly as a manual approval
does); it never originates from the model.
