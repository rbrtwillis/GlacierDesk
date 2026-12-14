# GlacierDesk project instructions

## Product and architecture

- GlacierDesk is a SwiftUI macOS 13+ application, built as a Swift Package with Swift tools 5.9. Keep changes compatible with those declared minimums unless the task explicitly changes them.
- Views own presentation and user interaction. `GlacierDeskModel` owns shared S3 browser state/actions separately from `ContentView`. Keep AWS process management in `AWSCLICommandRunner`, AWS command/domain operations in `AWSService`, transfer orchestration in the S3 and legacy transfer coordinators, and transfer lifecycle/recovery state in the corresponding state and queue types. Avoid moving process, persistence, or transfer policy into view bodies.
- AWS CLI v2 is an external runtime dependency. Use the selected named profile and preserve account/identity checks. Do not add an independent credentials store or collect AWS secrets in the app.
- `DurableTransferQueue` is a local SQLite record of transfer intent and state, not a credential store. Preserve its secret-free schema and migration compatibility. Keep large inventory/archive data disk-backed or streamed where existing code does so; avoid loading unbounded AWS outputs into memory.
- File uploads use user-selected URLs, security-scoped access, identity/bookmark checks, and private temporary snapshots. Preserve source validation and cleanup behavior when changing upload preparation, retry, or cancellation paths. Downloads must continue to verify/complete into temporary files before replacing user destinations.
- Treat AWS outcomes after timeouts, cancellation, or persistence failures as potentially uncertain. Do not automatically retry operations that can duplicate archives, incur charges, or overwrite remote configuration without explicit review and suitable identity checks.

## Change and validation guidance

- Keep `CHANGELOG.md` as a persistent release history. For each user-visible change or material fix, add a concise entry under `Unreleased`; when preparing a version, move the relevant entries into a dated version section without deleting prior history.
- Keep version metadata in `scripts/build-app.sh`, the README, and the changelog consistent when changing the app version.
- Add or update focused tests under `Tests/GlacierDeskTests` for changed behavior, especially failure, cancellation, retry, persistence, and identity-check paths. Prefer injected fake executables and local temporary fixtures over AWS access.
- The standard local test command is `swift test`. Build the development app with `bash scripts/build-app.sh` when build verification is needed. Do not claim UI, signing, notarization, or AWS integration validation unless those steps actually ran.
- CI runs the Swift tests and app build on macOS and checks changed lines with `git diff --check`; keep these checks green for source and documentation changes.
- Do not run live AWS mutations or chargeable integration tests without a specifically authorized test environment. This includes uploads, deletions, restores, lifecycle changes, and throughput tests.
- Do not commit generated app bundles, build products, local AWS configuration, credentials, or user data.

## Repository references

- `README.md` documents user workflows, permissions, charges, and known limitations; update it when behavior or setup changes.
- `PLAN.md` tracks known limitations and planned work. Update it when resolving or materially changing an existing item.
- `DESIGN.md` contains visual identity guidance; consult it for user-facing visual changes.
- `scripts/build-app.sh` builds the local unsigned app. `scripts/release.sh` signs and submits a build for notarization, which uploads the app to Apple; do not invoke release steps unless explicitly requested.
