## Summary

<!-- What problem does this change solve, and how? Link related issues with "Closes #123". -->

## Changes

<!-- Bullet list of the notable changes. Keep the scope focused. -->

## Safety checklist

- [ ] Source files are never written without an explicit, user-confirmed Push.
- [ ] Every workspace path touched by new code goes through `WorkspacePathGuard` / `LocalGuard`.
- [ ] The rule-guard prompt is still rebuilt and injected before every model request.
- [ ] High-risk operations (delete, clear, replace original) still require confirmation.
- [ ] Terms follow `docs/terminology.md` (one name everywhere).
- [ ] No generated, build, or personal files are committed.

## Verification

- [ ] `cd Packages/SandWorkKit && swift test`
- [ ] `xcodegen generate` and `xcodebuild -project SandWork.xcodeproj -scheme SandWork -configuration Debug CODE_SIGNING_ALLOWED=NO build`
- [ ] `./scripts/benchmark.sh` (if performance-relevant)
- [ ] Acceptance checklist in `docs/acceptance.md` updated (if behavior or criteria changed)

## Screenshots / recordings

<!-- For user-facing changes, attach a screenshot or short recording. -->