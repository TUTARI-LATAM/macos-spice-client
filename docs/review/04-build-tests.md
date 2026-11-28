# Build/tests/release review (commit 3914318)

Scope: `Packages/SpiceKit/Package.swift`, `SpiceClient.xcodeproj` + shared scheme,
`.github/workflows/{ci,release}.yml`, `scripts/make-dmg.sh`, `Casks/macos-spice-client.rb`,
and the build/test/release claims in `AGENTS.md`, `README.md`, `docs/DMG.md`,
`docs/PLAN-EQUIPO.md`, `docs/PROXMOX.md`.

Repository identity checked against the remotes: `origin` is
`https://github.com/TUTARI-LATAM/macos-spice-client.git` (a public fork of
`rrosson/macos-spice-client`, itself a fork of `pawelwiecaszek/macos-spice-client`). HEAD is
`3914318`, the latest push on TUTARI `main` (GitHub API, 2026-11-28T21:22:14Z).

## Executive summary (5 bullets)

1. **The fork has no working CI/release automation today.** Both workflows are registered as
   `active`, but the GitHub Actions API reports **0 runs** for `CI` and `Release` even though
   `main` received pushes on 2026-11-28T21:21–21:22Z after the workflows were registered. The
   TUTARI remote has no tags and no releases, so `release.yml` has never produced anything.
2. **Distribution points at upstream.** `Casks/macos-spice-client.rb` `url`/`homepage` and the
   README install/download/clone links target `pawelwiecaszek/...`, and the cask checksum is
   literally the upstream 0.1.1 DMG digest (`03f5dba…`). Installing from this repo therefore
   installs upstream 0.1.1, not this fork; `release.yml` only rewrites `version`/`sha256`.
3. **CI validates only `swift test` plus a Debug app build.** The 207 hosted
   `AppIntegrationTests` and 8 XCTest UI tests are never compiled or run, and the shared scheme
   registers only 5 of the 11 package test suites, so the documented "All tests" command skips
   ~112 test functions.
4. **The whole Release/DMG/signing path runs only on a tag push and has never run.** CI never
   builds Release, never runs `scripts/make-dmg.sh`, and never checks the universal binary,
   hardened-runtime entitlements or DMG; the first release tag will be the first execution of
   the forked release workflow (the make-dmg step was added in `a31e9d6` after the last upstream
   release).
5. **Versioning and identity are still upstream-shaped.** Local tags 0.1.0/0.1.1 point at
   pre-fork commits, `make-dmg.sh` falls back to those tags, re-running a tag can clobber the
   published bytes, the runner/Xcode version is unpinned and unrecorded, and
   `com.pawelwiecaszek.*` identity is hardcoded in 21 occurrences across 16 source/plist/test
   files beyond the cask/README.

## Findings

### Critical

#### BT-01 — CI and Release workflows are inert on the fork (Actions not enabled; 0 runs ever)

- **File:line:** `.github/workflows/ci.yml:4-9`, `.github/workflows/release.yml:8-12`;
  GitHub API evidence for `TUTARI-LATAM/macos-spice-client`: repo `created_at`
  2026-11-28T20:47:51Z, workflows registered `2026-11-28T21:10:32Z` with `state: active`,
  `GET /actions/runs` and `GET /actions/workflows/434075985/runs` both `total_count: 0`,
  latest `main` commits pushed 2026-11-28T21:21:26Z–21:22:14Z, `GET /tags` and
  `GET /releases` both `[]`.
- **Impact:** Pushes to `main` were made after the workflows existed and still produced no runs,
  which is the signature of GitHub Actions being disabled on a fork (forks start with Actions
  disabled; the setting itself is not readable without auth — `/actions/permissions` returns 401).
  Neither workflow has `workflow_dispatch`, so they cannot even be started by hand. Consequences:
  no CI signal at all, no branch checks, and the first tag push becomes the first-ever execution
  of a release path that the fork modified (make-dmg invocation at `release.yml:105-118`).
  Every "CI does X" statement in `docs/DMG.md:104-129` is currently hypothetical.
- **Fix:** enable Actions for the fork; add `workflow_dispatch` (with a `dry_run` input for
  Release); push a throwaway branch/PR and get one green CI run; run the release workflow in
  dry-run mode before tagging.
- **Effort:** S

#### BT-02 — Cask and README point at upstream `pawelwiecaszek`; release only rewrites version/sha256

- **File:line:** `Casks/macos-spice-client.rb:7-8`, `:10`, `:13`; `README.md:71-72`, `:79`,
  `:95`; `.github/workflows/release.yml:153-170` (and `:138-151`); already documented as a known
  blocker in `docs/DMG.md:125-129`, `docs/PROXMOX.md:180`, `docs/COMPARACION-SPICE.md:150-152`.
- **Impact:** The cask's `sha256 "03f5dba9…"` is the exact published digest of the upstream
  `pawelwiecaszek` 0.1.1 DMG asset (GitHub release API), so `brew tap …/pawelwiecaszek/…` +
  `brew install --cask macos-spice-client` today installs the *upstream* 0.1.1 app without any
  of the fork's Ravada/Proxmox/display work. After the first TUTARI stable tag, the cask update
  step writes the TUTARI version and checksum into a cask whose URL still resolves to
  `pawelwiecaszek`; that version does not exist upstream, so `brew install` will 404 or report a
  checksum mismatch. The workflow's "Verify published checksum" step only re-downloads the asset
  from TUTARI's own release, so it cannot catch the URL/checksum divergence.
- **Fix:** decide fork identity first (see BT-09); change cask `url`/`homepage` to the fork and
  update README tap/clone/release links; add release assertions that the cask URL host equals
  `github.repository` and that its DMG URL/checksum resolves before committing the cask.
- **Effort:** S

### High

#### BT-03 — CI never runs `xcodebuild test`; 207 hosted app tests and 8 UI tests are never compiled or run

- **File:line:** `.github/workflows/ci.yml:49-64` (only `swift test` + Debug `xcodebuild build`),
  `.github/workflows/release.yml:73-92` (same), `SpiceClient.xcodeproj/xcshareddata/xcschemes/SpiceClient.xcscheme:8-24`
  (BuildAction contains only the app target), `SpiceClient.xcodeproj/project.pbxproj:149-160`
  and `:395-420` (`SpiceClientTests`, hosted via `TEST_HOST`), `AppIntegrationTests/` (28 files,
  207 `@Test`), `App/Tests/SpiceClientUITests.swift:4-28` (8 XCTest cases).
- **Impact:** CI never builds test targets at all (`xcodebuild build` does not build targets that
  only have `buildForTesting`), so a compile break in `AppIntegrationTests` or the UI tests
  merges green. Local claims such as `docs/DEVELOPMENT_ROADMAP.md:232-233`, `:243`, `:261`
  ("All 448 package and 207 hosted tests pass") are manual evidence only and cannot be
  reproduced by CI. `AGENTS.md:331` ("`SpiceClientTests` is included in the shared Xcode
  scheme") is true, but the scheme is never exercised by CI.
- **Fix:** after the app build, run
  `xcodebuild test -project SpiceClient.xcodeproj -scheme SpiceClient -configuration Debug -destination 'platform=macOS,arch=arm64' -only-testing:SpiceClientTests -derivedDataPath build/DerivedData`;
  run the UI test target in a separate macOS job (or nightly), and add `build-for-testing` to PRs.
- **Effort:** M

#### BT-04 — Shared scheme is stale: 5 of 11 package suites are registered, and the app buildable name is wrong

- **File:line:** `SpiceClient.xcodeproj/xcshareddata/xcschemes/SpiceClient.xcscheme:47-96`
  (VVFileTests, SpiceWireTests, SpiceCodecsTests, SpiceTransportTests, SpiceChannelsTests only)
  vs `Packages/SpiceKit/Package.swift:53-66` (11 suites); scheme `:18` (`BuildableName="SpiceClient.app"`)
  vs actual product `MacOS Spice Client.app` (`project.pbxproj:25`, `:128`; `PRODUCT_NAME` at
  `:328`, `:360`; also scheme `:115`, `:131`). `AGENTS.md:99-101` calls this command "All tests".
- **Impact:** `xcodebuild … test` silently skips `USBRedirWireTests`, `USBEmulationTests`,
  `SpiceKitTests`, `RavadaTests`, `ProxmoxTests` and `AudioHostTests` — about 112 `@Test`
  functions (6/15/27/18/7/39) — so the documented "All tests" check is wrong and gives false
  confidence when a developer only runs the scheme. The scheme has been stale since
  `b99a85c` (the initial commit already declared 10 package suites but registered 5), and
  `RavadaTests` was added later without being registered. The mismatched `BuildableName`
  (`SpiceClient.app`) is leftover metadata from before `PRODUCT_NAME` was set to
  `MacOS Spice Client`.
- **Fix:** regenerate the shared scheme from the current package (add the six missing
  `TestableReference`s), fix the app buildable name to `MacOS Spice Client.app`, and add a small
  CI check comparing scheme testables with `Package.swift` testTarget names.
- **Effort:** S

#### BT-05 — Release build, universal lipo, signing checks and DMG are only exercised on a tag push (never in CI)

- **File:line:** `.github/workflows/ci.yml:53-64` (Debug build only);
  `.github/workflows/release.yml:8-12` (tags only), `:77-92` (Release universal build),
  `:94-103` (codesign/entitlements/lipo), `:105-118` (`scripts/make-dmg.sh --app …`);
  `scripts/make-dmg.sh:94-118` (build path) and `:125-137` (signature/entitlement checks).
- **Impact:** Release-only failures (whole-module optimization, hardened runtime + sandbox
  entitlements signing, the `x86_64` slice, Release Metal compilation, the make-dmg
  build/log-parsing path) are discovered only after a tag is pushed, and `docs/DMG.md:137-143`
  says a bad tag must not be rebuilt. `scripts/make-dmg.sh` itself is never run by CI; its
  release integration exists only in `release.yml:105-118`, where it is called in `--app` mode,
  so the script's build/test/warning path is untested automation.
- **Fix:** add a CI job that builds Release and runs
  `scripts/make-dmg.sh --skip-tests --archs arm64 --output build/ci` (DMG creation and signature
  checks included); add a `workflow_dispatch` release dry-run that builds the DMG but skips
  publish/cask steps.
- **Effort:** M

### Medium

#### BT-06 — Version stamping can publish mislabeled/wrong artifacts (inherited tags, make-dmg fallback, re-run clobber)

- **File:line:** local tags `0.1.0` → `b99a85c` and `0.1.1` → `a845649` (both pre-fork upstream
  commits, ancestors of HEAD; TUTARI has no tags/releases); `scripts/make-dmg.sh:81-88` derives
  `VERSION` from `git describe --tags --abbrev=0 --match '[0-9]*'` (currently `0.1.1` for HEAD)
  and `:8` advertises running with no `--version`; `.github/workflows/release.yml:8-12`
  (tag-trigger), `:86` (`CURRENT_PROJECT_VERSION="$GITHUB_RUN_NUMBER"`), `:127-136`
  (`gh release upload … --clobber` for an existing release).
- **Impact:** Running `scripts/make-dmg.sh` without `--version` on current HEAD produces
  `MacOS-Spice-Client-0.1.1.dmg` containing fork code — the same filename/version as the upstream
  0.1.1 release. Pushing the inherited tags (`git push --tags`, once Actions is enabled) would
  trigger `release.yml` for pre-fork commits, publish a DMG for stale code as 0.1.x, and rewrite
  the cask sha against the upstream URL (BT-02). Re-running a tag workflow replaces assets with
  different bytes (`CFBundleVersion` = run number), contradicting `docs/DMG.md:137-143`
  ("Un tag = un binario").
- **Fix:** delete/rename the inherited tags or require explicit `--version` plus a
  tag/commit/clean-tree consistency check in `make-dmg.sh`; refuse `--clobber` re-upload unless a
  `force` input is supplied; derive `CURRENT_PROJECT_VERSION` from the commit (or freeze it at
  tag time) instead of the run number.
- **Effort:** S

#### BT-07 — Runner and toolchain are not reproducibly pinned, and the toolchain version is not recorded

- **File:line:** `.github/workflows/ci.yml:20`, `:45-47`; `.github/workflows/release.yml:28`,
  `:66-71`, `:134-135`; `docs/DMG.md:120-124`, `:139-141`, `:153-165`.
- **Impact:** `runs-on: ${{ vars.MACOS_RUNNER || 'macos-26' }}` floats with GitHub's image
  updates, `XCODE_PATH` is an optional unset repo variable, and the only `xcodebuild -version`
  output goes to the console (`ci.yml:46`) — nothing pins or records the Xcode/macOS build used
  for a binary, even though `docs/DMG.md` says the release must record it. The Xcode 26 Metal
  toolchain download is swallowed with `|| true` (`ci.yml:47`, `release.yml:71`), turning a
  missing-component failure into a confusing later build error. The same tag can therefore
  produce different binaries depending on the runner image, with no audit trail.
- **Fix:** pin runner image and Xcode via required repo/env settings (fail if unset), write
  `xcodebuild -version`/`sw_vers` to `$GITHUB_STEP_SUMMARY` and the release body, fail fast on
  the Metal toolchain download, and upload `build/xcodebuild.log` as an artifact.
- **Effort:** S

#### BT-08 — The warning gate is incomplete, and package/test-target warnings are not errors

- **File:line:** `.github/workflows/ci.yml:61`, `.github/workflows/release.yml:89`,
  `scripts/make-dmg.sh:114` all grep only `\.swift:[0-9]+:[0-9]+: warning`;
  `Packages/SpiceKit/Package.swift:10-12` (`strictSettings` has only `ExistentialAny`, no
  warnings-as-errors) and `:53-66` (test targets get no `swiftSettings`); app/test targets do set
  `SWIFT_TREAT_WARNINGS_AS_ERRORS = YES` (`project.pbxproj:271`, `:296`).
- **Impact:** Warnings without a `file:line:col` prefix (linker `ld: warning:`, build-system and
  package-graph warnings) and all warnings in the package's test targets pass. Because CI never
  builds test targets (BT-03), warnings or errors introduced there are invisible. The
  package's own documented primary commands (`swift build` / `swift test`, `AGENTS.md:93`,
  `:111`) do not treat warnings as errors at all.
- **Fix:** run `swift test -Xswiftc -warnings-as-errors` (and `swift build`) in CI, or add a
  warnings-as-errors setting for the package's non-test targets; build test targets in CI;
  broaden the log grep to `warning:` and cover `ld:`/build-system output.
- **Effort:** S

#### BT-09 — Fork identity is still hardcoded in 21 occurrences across 16 source/plist/test files, beyond the cask/README

- **File:line:** `SpiceClient.xcodeproj/project.pbxproj:326`, `:358`
  (`PRODUCT_BUNDLE_IDENTIFIER = com.pawelwiecaszek.spiceclient`);
  `App/Resources/Info.plist:18`, `:26` (UTI `com.pawelwiecaszek.spiceclient.vv`);
  `Packages/SpiceKit/Sources/SpiceChannels/Logging.swift:10` (log subsystem) and 8 more
  `Logger(subsystem:)` sites, e.g. `App/Session/SessionController.swift:66`;
  `Packages/SpiceKit/Sources/Proxmox/ProxmoxKeychain.swift:8` (Keychain service);
  `App/Session/SessionWindowManager.swift:117` (`UTType(importedAs:)`);
  `Casks/macos-spice-client.rb:33-34` (zap paths); test-store prefixes
  `App/Tests/SpiceClientUITests.swift:13`, `App/Ravada/RavadaPortalStore.swift:183`, `:192`.
  Documented as undecided in `docs/PROXMOX.md:174-192`, `docs/PLAN-EQUIPO.md:308`, `:372`,
  `:378-379`.
- **Impact:** If the fork is installed alongside the upstream app, both share the sandbox
  container/Keychain domain and both register the same imported `.vv` UTI with
  `LSHandlerRank = Default`, so which app opens a `.vv` is undefined. Changing the identity after
  a release requires Keychain/container migration, and UI/hosted tests encode the old prefix.
  The docs say "decide before the first release" but nothing in the build/release automation
  enforces or blocks it.
- **Fix:** decide option A vs B (`docs/PROXMOX.md:188-193`) now; for the clean option change
  bundle ID, UTI, `Logging.subsystem`, Keychain service (with migration), zap paths, test suite
  prefixes and README/cask in one change; add a release guard that refuses to publish while
  `pawelwiecaszek` identity remains in the product.
- **Effort:** M

#### BT-10 — Public install path ships an ad-hoc, un-notarized app; release has no notarization or Gatekeeper verification

- **File:line:** `.github/workflows/release.yml:77-118` (no notarization/staple/spctl step);
  `SpiceClient.xcodeproj/project.pbxproj:308`, `:339` (ad-hoc `CODE_SIGN_IDENTITY = "-"`),
  `:313`, `:345` (hardened runtime), `:307`, `:338` (sandbox entitlements);
  `Casks/macos-spice-client.rb:24-30`; `README.md:82-88`; `docs/DMG.md:167-184`, `:188-214`.
- **Impact:** Both documented install paths (Homebrew and downloaded DMG) deliver a binary that
  every user must manually release through **System Settings › Privacy & Security › Open Anyway**;
  the cask is presented as a normal `brew install` path but cannot complete without that manual
  OS override, and the release workflow never verifies `spctl --assess` or `stapler validate`.
  `AGENTS.md` §11 M8 says signing/notarization is out of scope, which conflicts with advertising
  the Homebrew/release path to end users.
- **Fix:** either add a Developer ID + `notarytool` job with secrets (`docs/DMG.md:174-184`) and
  verify `spctl --assess --type execute` + `stapler validate`, or explicitly mark these releases
  and the cask as unsigned/local builds and remove the public "brew install" instructions until
  notarization exists.
- **Effort:** M (or L if documentation-only)

### Low

#### BT-11 — Dead paths and stale claims in the build/test documentation

- **File:line:** `AGENTS.md:104` (`open … Fixtures/sample.vv` — no such file; real fixtures are
  under `Packages/SpiceKit/Tests/Fixtures/vv/`, e.g. `plain-qemu.vv`); `docs/PLAN-EQUIPO.md:125`,
  `:338` (write scope `docs/security` never created); `docs/PLAN-EQUIPO.md:16` ("`swift test`: 124
  tests pasan" vs 449 `@Test` annotations in `Packages/SpiceKit/Tests` today — and
  `docs/DEVELOPMENT_ROADMAP.md:232-233`, `:243`, `:261` quote 445-448 package + 195-207 hosted
  tests); `Packages/SpiceKit/Package.swift:4-6` claims the pure modules "build and test on Linux,
  which keeps them easy to fuzz in CI" — there is no Linux job, the package as a whole imports
  Darwin-only frameworks (`SpiceTransport`/Network, `USBHost`/IOKit, `AudioHost`/CoreAudio), and
  the only "fuzzing" is deterministic mutation tests
  (`Packages/SpiceKit/Tests/SpiceWireTests/SpiceWireTests.swift:165`,
  `Packages/SpiceKit/Tests/USBRedirWireTests/USBRedirCodecTests.swift:119`,
  `Packages/SpiceKit/Tests/VVFileTests/VVFileParserTests.swift:176`).
- **Impact:** A maintainer following `AGENTS.md` opens a nonexistent fixture; the plan's test
  count and security-scope path are wrong; the manifest comment promises CI coverage (Linux/fuzz)
  that does not exist. These are exactly the claims used to justify "tested" status.
- **Fix:** correct the path, create/remove `docs/security`, update the test counts or point to a
  generated report, and either add a Linux lane for the pure targets plus a real fuzz lane or
  delete the Linux/fuzz claim.
- **Effort:** S

#### BT-12 — Manifest/build-setting drift: under-declared test dependencies, stale version defaults, brittle TEST_HOST

- **File:line:** `Packages/SpiceKit/Package.swift:53` (VVFileTests declares only `VVFile`, but
  `Packages/SpiceKit/Tests/VVFileTests` imports `USBRedirWire`) and `:59` (SpiceKitTests declares
  only `SpiceKit`, but imports `@testable SmartcardHost`); `project.pbxproj:325`, `:357`
  (`MARKETING_VERSION = 0.1`) and `:311`, `:343` (`CURRENT_PROJECT_VERSION = 1`) vs released
  `0.1.1` in `Casks/macos-spice-client.rb:7`; `project.pbxproj:404`, `:417`
  (`TEST_HOST = "$(BUILT_PRODUCTS_DIR)/MacOS Spice Client.app/Contents/MacOS/MacOS Spice Client"`).
- **Impact:** The declared dependency graph is incomplete: these two test targets import modules
  they do not declare and currently rely on transitive module visibility/linking rather than a
  real dependency edge, so the manifest is wrong and would break under stricter dependency
  checking or a package split. A plain Xcode/README build (`README.md:97-99`) or archive
  produces a 0.1 app while the published cask is 0.1.1 — only the release workflow injects the
  tag version. The hardcoded test host path silently breaks hosted tests if `PRODUCT_NAME`
  changes, and CI would not notice (BT-03).
- **Fix:** declare `USBRedirWire` in `VVFileTests` and `SmartcardHost` in `SpiceKitTests`; make
  `MARKETING_VERSION` derive from one source and bump it in the repo; use
  `$(BUILT_PRODUCTS_DIR)/$(PRODUCT_NAME).app/Contents/MacOS/$(PRODUCT_NAME)` (or a
  `TEST_TARGET_NAME`-derived host) for `TEST_HOST`.
- **Effort:** S

#### BT-13 — `make-dmg.sh` verification gaps (signature bypass, no arch assertion, no tag/clean-tree check) and token persistence

- **File:line:** `scripts/make-dmg.sh:60-61` (undocumented `--skip-signature-check` silently
  accepted), `:125-137` (signature/get-task-allow checks that the flag bypasses), `:134-136`
  (prints `lipo -archs` but never asserts `arm64 x86_64`, despite `docs/DMG.md:100` and `:209`),
  `:81-88` (only version-format validation; no clean-worktree or tag==version check), `:90-92`
  (`BUILD_NUMBER` from commit count, different from the release workflow's run number), `:46-48`
  (`--build-number` parsed but unused in `--app` mode, which is how `release.yml:111-112` calls
  it); `.github/workflows/ci.yml:37-38` and `release.yml:45-46` persist the `AUTHORIZATION`
  header (with `GITHUB_TOKEN`) in `.git/config` for the rest of the job.
- **Impact:** A release can be produced from a dirty tree/arbitrary commit labeled as any
  version, single-arch or wrong apps are accepted as "universal", and the signature gate can be
  skipped with an undocumented flag. The persisted token is masked in logs and no artifact is
  uploaded today, so it is not a current leak, but any future workspace-artifact upload would
  expose it.
- **Fix:** remove the skip flag from the release path (or refuse it under CI), assert `lipo -archs`
  contains both slices, require a clean tree and `git describe` == `--version`, document
  `--build-number` semantics, and `git config --unset http.https://github.com/.extraheader` at
  the end of the job.
- **Effort:** S

## CI/release checklist

| Check | Current state (commit 3914318) | Required action |
|---|---|---|
| Actions enabled on the repo | No: 0 runs for both workflows after pushes; no `workflow_dispatch` | Enable Actions; add `workflow_dispatch`; obtain one green CI run |
| Package tests on push/PR | Yes: `swift test` (`ci.yml:49-51`) | Keep |
| App builds on push/PR | Yes: Debug, arm64 (`ci.yml:53-64`) | Keep |
| Test targets compiled on PR | No | `xcodebuild build-for-testing` |
| Hosted tests run in CI | No: 207 `@Test` in `AppIntegrationTests` never run | Add `xcodebuild test -only-testing:SpiceClientTests` |
| UI tests run in CI | No: 8 XCTest cases | Separate macOS job/nightly |
| Scheme covers all package suites | No: 5/11; ~112 `@Test` missing | Regenerate scheme; compare to `Package.swift` |
| Release build in CI | No: tags only | Add Release build job |
| DMG creation in CI | No | Add `make-dmg.sh --skip-tests --archs arm64` job |
| Warnings gate | Partial: `.swift:line:col: warning` grep only | Package warnings-as-errors; broaden grep |
| Codesign/entitlements verified | Release only, get-task-allow only (`release.yml:94-103`) | Also verify sandbox/USB/smartcard/audio entitlements and `lipo` |
| Notarization / Gatekeeper | No: ad-hoc, no notarize/staple/spctl | Add Developer ID+notary job or mark releases unsigned |
| Universal binary asserted | No: `lipo -archs` printed only | Assert `arm64 x86_64` |
| Cask URL matches fork | No: `pawelwiecaszek` URL, upstream 0.1.1 sha | Fix URL/homepage/README; assert host before commit |
| Cask checksum matches cask URL | Not checked | `curl`/`brew fetch` the cask URL before committing cask |
| Tag hygiene / version | Inherited pre-fork 0.1.0/0.1.1 tags; make-dmg falls back to them | Delete/rename tags; require tag==version |
| Toolchain recorded | No: `-version` only to console; `macos-26` floating | Pin runner+Xcode; summary/release notes; artifact log |
| Release re-run safety | Clobbers same-tag assets (`release.yml:127-136`) | Refuse re-upload unless explicitly forced |
| Secrets in workflows | None committed; only `github.token`; token stored in `.git/config` | OK today; remove header after use; no workspace artifacts |
| Dead paths / stale claims | `Fixtures/sample.vv`, `docs/security`, "124 tests", Linux/fuzz comment | Correct docs or add the promised jobs |

## Test gaps

- **What CI actually runs:** `swift test` in `Packages/SpiceKit` (11 suites, 449 `@Test`
  annotations, including the deterministic mutation "fuzz" tests) and a Debug `xcodebuild build`
  of the app. Nothing else.
- **Never run in CI:** the hosted `AppIntegrationTests` (28 files, 207 `@Test`; app workflows
  such as Ravada portal/download, clipboard/file-transfer lifecycle, monitor layouts, USB and
  smartcard controller lifecycle) and the 8 UI smoke tests in `App/Tests`. These test targets are
  also not compiled by CI, so they can be broken without a red build.
- **Scheme gap:** `xcodebuild … test` omits `USBRedirWireTests`, `USBEmulationTests`,
  `SpiceKitTests`, `RavadaTests`, `ProxmoxTests`, `AudioHostTests` (~112 `@Test`), so the
  documented "All tests" command is not all tests even locally.
- **Release artifacts untested:** the `x86_64` slice of the universal build is compiled but never
  executed anywhere (runners are arm64), so the README's Intel claim is unexercised; there is no
  automated DMG mount/launch/first-run/Gatekeeper/checksum test; the DMG naming/`dmg_path=`
  protocol in `release.yml:105-118` was never executed.
- **No integration tests against real infrastructure:** no automated SPICE server, Proxmox API,
  Ravada portal, USB device, smartcard or multi-monitor session test; the docs rely on
  user-reported acceptance (`docs/CLIENT_CAPABILITIES.md`, `docs/COMPARACION-SPICE.md`,
  `docs/DEVELOPMENT_ROADMAP.md:232-233`).
- **No coverage measurement** and no coverage threshold anywhere in the scheme/workflows.
- **No perf gate:** `Packages/SpiceKit/Tests/SpiceCodecsTests/BenchmarkTests.swift:5-8` is
  print-only and only runs under `swift test -c release --filter Benchmark`, which CI never runs
  (intentional per the file comment, but it means no regression signal).
- **No test of packaging metadata:** nothing checks the `.vv` UTI/`Info.plist` registration,
  the sandbox entitlements, or that the built app actually opens a `.vv` (the UI smoke test only
  asserts launcher buttons exist, `App/Tests/SpiceClientUITests.swift:18-28`).

## Things I could not verify

1. **No build or test execution was possible here.** `xcodebuild` is unavailable
   (`xcode-select -p` → `/Library/Developer/CommandLineTools`; `xcodebuild` reports "requires
   Xcode"), so I could not resolve the scheme, compile the app/test targets, run `xcodebuild
   test`, sign, or build a DMG. `swift package dump-package` did succeed (Swift 6.4.2), so the
   manifest itself parses; no `swift test` was run (heavy and out of scope).
2. **The Actions-disabled state is an inference**, strong but not authenticated: the public API
   shows 0 runs after post-registration pushes and fork history, but `/repos/.../actions/permissions`
   requires auth (401), so I could not read the actual repository setting.
3. **Runner availability and permissions on the TUTARI account:** whether `macos-26` runners are
   available/within minutes budget, whether the org allows `contents: write` for `GITHUB_TOKEN`
   (`release.yml:169` `git push origin main`), and whether `main` is branch-protected, are
   repository settings I cannot read.
4. **Whether Release signing/entitlements actually succeed on a clean machine:** the ad-hoc
   sandbox entitlements (`device.usb`, `smartcard`, `device.audio-input`) and hardened runtime
   under `CODE_SIGN_IDENTITY="-"` need a real build plus a clean Mac; not verifiable here.
5. **Whether the hosted tests/UI tests pass on a GitHub macOS runner** (sandboxed host app,
   WindowServer/UI test runner) — CI has never run them and I cannot build.
6. **Cask behavior end-to-end:** I verified via the GitHub API that the cask sha256 equals the
   upstream 0.1.1 asset digest and that TUTARI has no releases, but I did not run `brew`/download
   the 3.4 MB DMG to test the install path.
7. **Whether the scheme's Swift-package `BlueprintIdentifier`s resolve for all five registered
   suites** (needs Xcode); the missing suites and the app `BuildableName` mismatch are verified
   from the XML/project files.
8. **Whether `xcodebuild -downloadComponent MetalToolchain` succeeds on the runner image** and
   whether the 45-minute CI timeout is sufficient for `swift test` + the app build.
