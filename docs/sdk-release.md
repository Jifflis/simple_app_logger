# SDK release checklist

## Purpose

Release a quota-compatible Simple App Logger SDK before any App Logger API
project enters active daily-quota enforcement. Preparing or validating a
release does not authorize publishing it.

## Release candidate

- Version: `0.1.0`
- Quota behavior: retain queued logs and pause until the server-provided reset
- Emergency behavior: retain queued logs as an ordinary rate-limit event
- Diagnostics: optional payload-free delivery status and quota-loss summaries
- API dependency: ingestion diagnostics and installation authentication must be
  deployed before selecting an active enforcement cohort

## Blocking owner decision

`LICENSE` is still a placeholder. The repository owner must select and approve
the package license before publication. Do not invent a license, remove the
file, or publish while the placeholder remains.

## Validation

Run from the package root:

```text
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test --no-pub
flutter pub publish --dry-run
```

The publish dry run may access pub.dev but must not upload a package. Resolve
every package-content error and review warnings before requesting publication.

## Approved release sequence

1. Replace the placeholder `LICENSE` with the owner-approved license text.
2. Re-run formatting, analysis, tests, and the publication dry run.
3. Review the generated archive contents for credentials, local paths, build
   artifacts, and unrelated files.
4. Commit release preparation using Conventional Commit syntax.
5. Publish only after explicit approval and authenticated pub.dev access.
6. Create and push the `v0.1.0` tag only after publication succeeds.
7. Record the published version and time in the API rollout evidence.
8. Confirm the selected internal applications have upgraded before moving the
   API from `disabled` to `shadow`; do not infer adoption from publication.

## Rollback

Do not delete a published version. If a release is unusable, stop rollout,
publish a corrected patch version, and keep API enforcement disabled or in
shadow mode until compatible adoption is verified.
