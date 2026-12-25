# EARS Specs: CI Failure Diagnosis

- [x] **CI-DIAGNOSIS-001** — When CI diagnosis reduces a job log into repair
  context, the system SHALL report the observed failure evidence (error and
  assertion output) inside the context budget, SHALL anchor the retained
  window on the most recent failure output, and SHALL mark truncation. A
  command definition echoed by the runner SHALL NOT be reported as an observed
  failure.

- [x] **CI-DIAGNOSIS-002** — When CI diagnosis derives failure signals from
  the extracted context, the system SHALL require an unambiguous signal for
  each type — an incidental mention of a symptom SHALL NOT produce a signal —
  and the rendered repair guidance SHALL present every signal as an unconfirmed
  lead to check against the failing step rather than as an established cause.

- [x] **CI-DIAGNOSIS-003** — When CI diagnosis includes workflow configuration
  in the repair context, the system SHALL bound the aggregate rendered size —
  headings, fences, separators and truncation markers included — to the
  configured workflow budget, SHALL mark a truncated file, and SHALL keep the
  retained content fenced.

- [x] **CI-DIAGNOSIS-004** — When CI diagnosis builds repair context, the
  system SHALL redact secrets and normalize invalid encodings in the reported
  check output, the job log and the workflow excerpt, SHALL pin workflow
  content to the requested revision, and SHALL treat a GitHub fetch failure as
  an unavailable excerpt with a structured warning instead of a diagnosis.
