# iOS Release Workflow

Conduit uses `main` for ongoing development and a short-lived release branch for each TestFlight/App Store candidate. The release branch is the controlled snapshot that gets tested and shipped while unrelated work continues on `main`.

## Branch and PR model

- `main` is the development source of truth.
- `release/<marketing-version>` is cut from a known `main` commit for one release candidate.
- A release PR targets `main` and stays open as the audit trail for that candidate. Keep it draft while the candidate is still being tested; mark it ready only after final QA.
- Do not merge unrelated `main` work into the release branch. Only backport fixes that are required for that release.

The release branch must not be reused for the next release. After shipping, keep the release tag and start a new release branch from the latest `main`.

## 1. Cut a release candidate

Start after the feature PRs intended for the release have been merged into `main`:

```bash
git fetch origin
git switch main
git pull --ff-only origin main
git switch -c release/<marketing-version>
```

Update `project.yml` on the release branch:

- `MARKETING_VERSION` is the App Store version, such as `0.1.3`.
- `CURRENT_PROJECT_VERSION` is the monotonically increasing build number. Every new TestFlight/App Store upload needs a new build number.

Then regenerate and commit the release metadata. The generated `Conduit.xcodeproj` is not the source of truth; `project.yml` is.

```bash
xcodegen generate
git add project.yml
git commit -m "Prepare <marketing-version> build <build-number> for TestFlight"
git push -u origin release/<marketing-version>
```

Open a draft PR from `release/<marketing-version>` to `main`, for example:

> Prepare `<marketing-version>` build `<build-number>` for TestFlight / App Store

The PR description should include the marketing version, build number, starting `main` commit, and the intended release scope.

## 2. Test the release branch

Build and test from the release branch itself. Do not test a moving `main` checkout and assume it represents the candidate.

**Which run certifies a candidate.** PR CI (`ci.yml`) is a light smoke gate —
it compiles the app and runs a curated slice (`docs/CI.md`, CI v5) — and is
*not* a release verdict. A candidate is validated by **dispatching the Nightly
workflow on the release branch** (Actions > Nightly > Run workflow, pick the
branch, or `gh workflow run nightly.yml --ref <release-branch>`): the complete
unit suite, the timing/dormancy repeats and the complete UI suite on the exact
release head. Every job must pass. `nightly-rerun.yml` reruns only the
cron's runs and the overnight timer's (which sets `nightly`; leave it off), so
the result is the run you dispatched. A Nightly run on a different SHA certifies
nothing, and neither does one from before a rebase. There is no separate
release workflow.

If testing finds a bug:

1. Open a normal fix PR against `main`.
2. Merge that fix PR after review and CI pass.
3. Cherry-pick the merged fix commit into the release branch, preserving provenance with `-x`:

   ```bash
   git switch release/<marketing-version>
   git pull --ff-only origin release/<marketing-version>
   git cherry-pick -x <merged-fix-commit>
   ```

   If the fix PR was squash-merged, use the resulting squash commit SHA. Before cherry-picking, check whether an equivalent fix is already present on the release branch; if it is, skip the cherry-pick to avoid duplicate commits or an unnecessary conflict.

4. Increment `CURRENT_PROJECT_VERSION` for the next TestFlight upload, regenerate if needed, then commit and push the release metadata:

   ```bash
   git add project.yml
   git commit -m "Bump build number to <build-number> for TestFlight"
   git push origin release/<marketing-version>
   ```

5. Run the full test suite and repeat TestFlight testing.

The fix is merged into `main` first so ongoing development receives it even if the release candidate is later abandoned. If the cherry-pick conflicts, resolve the equivalent change on the release branch, run the full tests, and record the relationship in the release PR.

## 3. Freeze and ship

When the release candidate passes final QA:

1. Stop adding unrelated changes to the release branch.
2. Pin and record the exact candidate commit:

   ```bash
   RELEASE_SHA=$(git rev-parse HEAD)
   echo "$RELEASE_SHA"
   ```

3. Create an immutable tag containing both the App Store version and build number:

   ```bash
   git tag -a ios/v<marketing-version>-build-<build-number> \
     -m "iOS <marketing-version> build <build-number>" "$RELEASE_SHA"
   git push origin ios/v<marketing-version>-build-<build-number>
   ```

4. Archive and upload the app to App Store Connect from that exact tagged commit.
   Before uploading, check the archive: no shipped binary may weak-import a
   back-deployed Foundation symbol an early beta lacks (build 251 crashed at
   launch on iOS 27.2 betas that way; see "Back-deployed Foundation API in
   shipped targets" in FEATURE_MAP.md), and none may load ActivityKit,
   ImagePlayground or ContactsUI strongly (2.3.0 build 252 didn't launch on
   macOS 14 that way, issue 1877), and none may import a symbol strongly that the Mac's
   macOS SDK doesn't export to iPhone and iPad apps (builds 297-300 didn't
   launch on a Mac that way). Upload only when this passes:

   ```bash
   python3 scripts/check-weak-imports.py binaries --products <archive>.xcarchive/Products
   ```

   On the Mac, `conduit-save-dsyms` runs it after shelving the dSYMs. When it
   fails, it renames the archive to `<name>.xcarchive.blocked-weak-imports`,
   so `-exportArchive` can't find it, and exits non-zero. The rename is what
   blocks the upload: the generated per-build scripts don't stop on that exit.
   A build script that runs the check itself still adds `|| exit 1`, so its own
   step fails too.
5. Record the tag, commit SHA, marketing version, and build number in the release PR or release notes.
6. After the candidate has been uploaded and accepted for release, mark the release PR ready and merge it into `main`.

The tag and uploaded archive—not a later `main` commit—are the canonical record of what was released. Do not move or force-push a release tag.

## 4. Fixes after submission

If Apple rejects the build or QA finds a release-blocking issue after submission:

- Fix the issue in a PR against `main`.
- Merge it normally.
- Cherry-pick the merged fix into the release branch.
- Increment the build number, run the full tests, create a new tag, and upload a new candidate.

Never modify an already-uploaded tag. Each uploaded candidate gets a distinct build number and tag.

## Builds from a long-lived branch

`all-live` holds the all-live rework (several chats, and later several Hermes
instances, live at once). Its pull requests target `all-live`, never `main`,
and it merges back into `main` after each stage Eric has tested (Eric,
2026-11-13). Until then it has TestFlight builds of its own:

- Archive from the tip of `origin/all-live`, never from a local checkout or a
  PR branch, after its latest push has a green `CI Gate`.
- Give it the next free build number, from the same sequence as `main`'s
  builds: App Store Connect takes each number once per marketing version,
  whichever branch it came from. Keep `main`'s marketing version.
- Tag the archived commit `ios/all-live-v<marketing-version>-build-<build-number>`
  and run `check-weak-imports.py` on the archive, as for any upload.
- Send it to internal testers only, never the public beta group, with
  "all-live" and the merged PRs since the last all-live build in What to Test.
- Slices merge into `all-live` on a green CI Gate and clean reviews, without
  a build each. The first all-live build Eric tests carries stage 1 and
  stage 2 together, once two chats can stream at once (Eric, 2026-11-14).

`main` is merged into `all-live` often (a merge commit, never a rebase), so
its builds also carry what `main`'s have.

## Rules of thumb

- `main` is where fixes land first; the release branch is where approved fixes are backported.
- Keep release branches focused on the candidate: release metadata plus required fixes only.
- Do not merge all of `main` forward into a release branch.
- Do not reuse an old release branch for a later version.
- Always test and archive from the exact branch/tag being shipped.
