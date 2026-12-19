---
parent: native-closeout-validation-design.md
prefix: NATIVE-CLOSEOUT-VALIDATION
---

# Native closeout dependency requirements

- [ ] **NATIVE-CLOSEOUT-VALIDATION-001** — When an admitted synthetic
  merged-revision closeout run opts into prepared dependencies, Paid SHALL
  select only a current registered image matching all immutable target
  dependency inputs on the admitted host. Disabled selection SHALL leave
  ordinary unselected environments unchanged.
  *Tests:* `spec/services/review_dependency_images/closeout_selection_spec.rb`,
  `spec/services/review_dependency_images/selection_spec.rb`.
  *Code:* `app/services/review_dependency_images/closeout_selection.rb`,
  `app/services/review_dependency_images/selection.rb`.
- [ ] **NATIVE-CLOSEOUT-VALIDATION-002** — When a selected run is provisioned
  or verified, Paid SHALL reject changed run/target/mapping/recipe identity,
  revoked authority, changed or unavailable images, and incompatible hosts or
  architectures without replacing the selected environment or creating work.
  *Tests:* `spec/services/review_dependency_images/closeout_selection_spec.rb`,
  `spec/services/review_dependency_images/selection_spec.rb`.
  *Code:* `app/services/review_dependency_images/closeout_selection.rb`,
  `app/services/review_dependency_images/selection.rb`.
- [ ] **NATIVE-CLOSEOUT-VALIDATION-003** — Before a prepared native recipe
  runs, Paid SHALL verify actual image identity, nonroot execution, immutable
  checkout inputs, frozen dependencies and native SDK/parser/harness loads.
  Missing capability SHALL prevent the recipe and remain unavailable evidence.
  *Tests:* `spec/services/review_dependency_images/verify_spec.rb`,
  `spec/services/technical_prerequisites/validate_execution_spec.rb`.
  *Code:* `app/services/review_dependency_images/verify.rb`,
  `app/services/technical_prerequisites/validate_execution.rb`.
- [ ] **NATIVE-CLOSEOUT-VALIDATION-004** — When prepared validation finishes,
  Paid SHALL retain selected target/image/recipe identities, actual command
  outcome and cleanup through normal native evidence. Capacity deferral and
  cancellation SHALL preserve existing ownership and finite execution
  authority. A passing check SHALL NOT establish whole-source acceptance.
  *Tests:* `spec/services/closeout_verifications/execute_spec.rb`,
  `spec/services/technical_prerequisites/validate_execution_spec.rb`.
  *Code:* `app/services/closeout_verifications/execute.rb`,
  `app/services/technical_prerequisites/validate_execution.rb`.
