# Tasks: Two-Iteration MVP Deployment

All tasks below are implementation specifications. This planning change only
records and separates the work; no live deployment or production mutation is
authorized by these tasks.

**Completion: 38/63 tasks (60%)**

**Completion: 11/63 tasks (17%)**

## 1. Shared Specification

- [x] 1.1 Define the explicit target map for local-Mac staging and production.
- [x] 1.2 Define the explicit target map for Cloud Shell staging and production.
- [x] 1.3 Define the exact-SHA provenance gate for every live path.
- [x] 1.4 Define Linux x86-64 artifact, checksum, manifest, and ELF validation
      for artifacts built only on `titan-compiler-vm`.
- [x] 1.5 Define IAP-only VM access and SSH key/user resolution.
- [x] 1.6 Define exact-ID canary and checkpoint advancement acceptance gates.
- [x] 1.7 Define success, failure, ambiguous, and abort cleanup semantics.
- [x] 1.8 Define production migration and live-deploy approvals as separate gates.

## 2. Iteration 1: Local Mac - Mini Make Targets

- [x] 2.1 Add a local-Mac host/tool preflight target.
- [x] 2.2 Add a staging preflight target.
- [x] 2.3 Add a staging dry-run target.
- [x] 2.4 Add a staging live-deploy target.
- [x] 2.5 Add a staging process-digest and canary/checkpoint verification target.
- [x] 2.6 Add a staging forced-health-failure rollback drill target.
- [ ] 2.7 Add read-only Mac production preflight for the exact SHA and target;
      stub-test refusal of missing or unexpected unit and environment contracts.
- [ ] 2.8 Add separate approved migration and read-only dry-run targets.
      Test protected backup, restore evidence, idempotence and no secret output.
- [ ] 2.9 Add the Mac live-deploy target using the reviewed installer;
      test separate migration and live approvals, exact SHA and refusal on failure.
- [ ] 2.10 Verify production process digest, exact canary and checkpoint
      advancement through the existing wrapper; test failure and ambiguous outcomes.
- [x] 2.11 Add staging and production cleanup/reconciliation targets.

## 3. Iteration 1: Local Mac - Consolidation

- [x] 3.1 Compose the staging mini targets into `mvp-mac-staging`.
- [ ] 3.2 Compose the Mac production mini targets into `mvp-mac-production`
      and the common dispatcher. Test read-only defaults, `LIVE=1` refusal
      without approvals, and unchanged staging behavior.
- [x] 3.3 Add a common `mvp-deploy` dispatcher with `PLATFORM=mac`.
- [x] 3.4 Require explicit `ENVIRONMENT=staging|production` and exact `SHA`.
- [x] 3.5 Document Mac build, IAP, approval, evidence, and cleanup procedures.
- [x] 3.6 Add focused shell tests for all Mac mini targets and refusal cases.
- [x] 3.7 Pass staging acceptance before production implementation is enabled.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.

## 4. Iteration 1: Local Mac - Staging Acceptance

- [x] 4.1 Preflight `titan-compiler-vm` from the Mac.
      Evidence: `evidence/staging-acceptance-4/4.1-4.3.txt`.
- [x] 4.2 Build the selected merged SHA on `titan-compiler-vm` and validate it
      as Linux x86-64.
      Evidence: `evidence/staging-acceptance-4/4.1-4.3.txt`.
- [x] 4.3 Run staging dry-run with no runtime mutation.
      Evidence: `evidence/staging-acceptance-4/4.1-4.3.txt`.
- [x] 4.4 Run staging live deployment.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.5 Verify process digest and exact canary delivery.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.6 Verify pre/post checkpoint metadata changed.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.7 Run and verify the forced health-failure rollback drill.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.8 Stop the staging service and VM and verify `TERMINATED`.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.9 Capture and review staging evidence before production work.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.

## 5. Iteration 1: Local Mac - Production Acceptance

- [ ] 5.1 After staging acceptance, record explicit owner migration approval
      for the exact merged SHA and production VM. This does not authorize deploy.
- [ ] 5.2 Back up and validate the legacy production unit and EnvironmentFile
      without exposing values. Verify the backup and restoration path.
- [ ] 5.3 Run the approved Mac migration only after backup verification;
      record its result without starting or swapping the service.
- [ ] 5.4 Run Mac production preflight and dry-run for the same SHA.
- [ ] 5.5 Obtain a separate explicit owner live-production approval for the
      same SHA and VM after migration and dry-run succeed.
- [ ] 5.6 Run the approved Mac production live deployment.
- [ ] 5.7 Verify process digest, exact canary delivery, and checkpoint advancement.
- [ ] 5.8 Confirm the production VM remains running.
- [ ] 5.9 Preserve the accepted SHA, approval references and evidence path in
      repository records. Complete Mac acceptance before Cloud Shell production.

## 6. Iteration 2: Cloud Shell - Separate Implementation

- [x] 6.1 Add separate Cloud Shell setup/documentation files.
- [x] 6.2 Add separate Cloud Shell preflight and tool/bootstrap targets.
- [x] 6.3 Add separate staging mini targets for IAP and evidence handling.
- [ ] 6.4 Add Cloud Shell production preflight, migration, dry-run and live
      targets using the proven Mac contract. Test both independent approvals,
      protected backup handling and exact-SHA refusal with stubbed IAP.
- [x] 6.5 Do not copy local-Mac implementation wholesale; reuse reviewed behavior
  only through explicit shared helpers or documented contracts.
- [x] 6.6 Add focused Cloud Shell shell tests using stubs, no VM mutation.
- [ ] 6.7 Record Cloud Shell staging acceptance before Cloud Shell production
      work. Reuse existing evidence if it matches the required SHA and checks.
      Separately verify live quoting from both Mac and Cloud Shell: Make
      environment variables, Python argument-list subprocess calls, and nested
      remote shell `shlex.quote()`/positional values must remain inert.
      Test spaces, quotes, shell metacharacters, `$()` and backticks. Stub,
      unit and dispatcher tests do not close this acceptance gate.

## 7. Iteration 2: Cloud Shell - Consolidation

- [ ] 7.1 Compose Cloud Shell staging mini targets into `mvp-cloud-shell-staging`.
- [ ] 7.2 Compose Cloud Shell production mini targets into
      `mvp-cloud-shell-production` and the common dispatcher. Test read-only
      defaults, separate approvals and failure propagation.
- [x] 7.3 Add a common `mvp-deploy` dispatcher with `PLATFORM=cloud-shell`.
- [x] 7.4 Ensure the Mac and Cloud Shell entry points share argument names,
  acceptance output, and refusal behavior.
- [ ] 7.5 Document separate local-Mac and Cloud Shell setup paths.
- [ ] 7.6 Retain platform-specific Make targets for troubleshooting and isolation.

## 9. Cloud Shell Production Acceptance

- [ ] 9.1 With owner coordination, verify Cloud Shell production preflight and
      dry-run on the exact merged SHA after Mac acceptance.
- [ ] 9.2 Record separate owner approval for any needed migration and for live
      deployment. Verify existing migration evidence before requesting a new
      migration. Run only the approved operations.
- [ ] 9.3 Verify the process digest, exact-ID canary, checkpoint advancement
      and production VM running state. Preserve evidence and report uncertainty.
- [ ] 9.4 Update the Mac and Cloud Shell runbooks with commands and results.
      Run focused shell tests and strict OpenSpec validation before closeout.

## 8. Validation and Closeout

- [ ] 8.1 Run local unit and shell test suites.
- [ ] 8.2 Run strict OpenSpec validation for this change.
- [ ] 8.3 Update the operator runbook with Mac-first and Cloud Shell-second steps.
- [ ] 8.4 Update `HANDOFF.md` only after evidence-backed staging and production
  outcomes exist.
- [ ] 8.5 Archive this change only after both iteration acceptance criteria pass.
- [ ] 8.6 Preserve unresolved Cloud Shell work in the separate Cloud Shell change
  rather than silently carrying it into the Mac MVP.
