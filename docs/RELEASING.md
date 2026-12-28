# Releasing Bear

[`VERSION`](../VERSION) is the project's version source. The App, website,
Docker image, DMG filenames, and new release tags use the same
`major.minor.patch` version.

Use the version script from the repository root.

```bash
./scripts/version.py get
./scripts/version.py check
./scripts/version.py bump-patch
# Use bump-minor or bump-major to reset the lower components.
# After editing VERSION directly, run ./scripts/version.py sync.
```

Commit `VERSION` and both files synchronized by the script. A push to `main`
that changes `VERSION` triggers the macOS release workflow, which creates the
tag. Re-running the workflow on the tagged commit republishes that release.

If GitHub cannot allocate a macOS arm64 runner, wait for that run to finish
or cancel it. In **Release on push → Run workflow**, choose the same ref
and select **Use an Intel runner**. This only changes the build host. Both
hosts run the full test suite and produce all three DMGs.

Use `./build.sh` for local installs and `./scripts/build.py --macos-release`
for DMGs. Both pass the macOS 14.0 deployment target and the active macOS
SDK version (26 or later) to the linker and verify them before signing.
With some Swift toolchains, a plain `swift build` records 14.0 for both
values, causing macOS to display the older menu bar window style.

## Release notes

Preview the Markdown for the current checkout before publishing.

```bash
python3 scripts/release_notes.py "$(./scripts/version.py get)" iuxt/Bear
python3 -m unittest discover -s scripts -p 'test_release_notes.py' -v
swift test --filter GitHubReleaseNotesTests
```

Use a full checkout with tags. The workflow finds the nearest reachable
`major.minor.patch` tag (also accepting a leading `v`), ignoring the current
version and prerelease tags. It lists up to 100 non-merge commit subjects
newest first, skipping version-only titles. The link compares the two tags.
For a first release, the script reads all history and links to the commits
at the new tag.

To add a note for a particular release, commit a Markdown file such as
`docs/releases/1.2.0.md` with the version bump. The first publication includes
that text and installation instructions. You can also edit the GitHub Release
directly. Keep both `<!-- bear:changelog:start -->` and
`<!-- bear:changelog:end -->` intact and put manual edits outside the marked
section. Reruns replace only the text between those markers.

Bear requests the GitHub Release for the version in the signed Sparkle feed
when Sparkle presents an update. It displays the marked section with links
to the full commit history and the release page. Older releases can supply
unmarked notes or just a GitHub comparison link. Missing notes and API errors
leave the update controls and links available.

## DMG layout and checks

The release build produces Apple Silicon, Intel and Universal images. It
uses `lipo` to combine the two verified executables before signing the
Universal app. Install Homebrew's `create-dmg` with `brew install create-dmg`
to use the same packager as CI. If unavailable, `hdiutil` packages the
same files. Neither path requires Finder, AppleScript or Python packages.

`Resources/dmg.DS_Store` is a single-leaf Finder template for `Bear 0.0.0`.
The build rewrites the background Alias in the `icvp` binary plist for
`Bear <version>` and copies `Resources/dmg.svg` to `.background/install.svg`.
It mounts every final image read-only and verifies the app, Applications
link, background and Finder records before moving any images to `.release/`.

Run the layout tests and verify a local release with

```bash
python3 -m unittest discover -s scripts -p 'test_dmg.py' -v
./scripts/build.py --macos-release --ad-hoc
(cd .release && shasum -a 256 -c SHA256SUMS)
```

## Sparkle updates

All three builds use the same `SPARKLE_PRIVATE_KEY` Actions secret.
Store the contents of the exported Sparkle key file directly, without another
round of Base64 encoding. Keep the file outside the repository. The matching
public key is embedded by `scripts/build.py`. Keep the key pair stable across
releases so earlier installations can verify new updates.

The release job signs the final DMGs and their feeds after any notarization.
It verifies signatures, download URLs and SHA256 checksums before publishing.
Each app reads its matching `appcast-arm64.xml`, `appcast-x86_64.xml` or
`appcast-universal.xml` from the latest GitHub Release. Publish the three
DMGs, their feeds and `SHA256SUMS` together. Regenerate the feeds and
checksums if any DMG changes.

To test the same flow locally, run the following from the repository root.

```bash
./scripts/build.py --macos-release --ad-hoc
./scripts/build.py --sparkle-appcasts < "/path/to/exported-sparkle.key"
```

The output is in `.release/`. Local installs with `./build.sh` only need the
public key. The first release with Sparkle requires a manual install for users
of 1.0.0. Subsequent releases use the UTC build number for update comparisons.

## Apple signing and notarization

The release job uses the `bear-signing` GitHub environment on `main`.
It selects the first available mode in this order.

1. A complete Developer ID Application and Apple notary configuration signs,
   notarizes and staples the app and DMGs.
2. A complete Apple Development configuration signs the app, nested code and
   all three DMGs without submitting anything to Apple for notarization.
   The public artifacts include the developer certificate and its subject
   (which can include an email). Gatekeeper may block these builds.
3. If no Apple credentials are configured, releases use ad-hoc signatures.
   Partial configuration with no usable mode, import failures and signing
   errors stop the build.

To configure development signing, store the Base64-encoded, password-protected
PKCS#12 identity in the Actions environment secret
`APPLE_DEVELOPMENT_CERTIFICATE_BASE64`. Store its password separately in
`APPLE_DEVELOPMENT_CERTIFICATE_PASSWORD`. Restrict deployment branches to
`main`. Use the same Apple Development identity for local builds to keep
the app's code signing requirement consistent across updates.

For a dry run, choose **Release on push → Run workflow** on `main` and select
**Build and verify signed DMGs without creating tags or publishing**. This mode
requires a certificate, skips Swift tests and Sparkle publication, and checks
all three DMGs and their checksums. To exercise the development path locally,
configure the identity as described in the README and run
`./scripts/build.py --macos-release --development`.

To build signed DMGs locally, import the certificate and either store notarization
credentials in a keychain profile:

```bash
xcrun notarytool store-credentials Bear-notary
DEVELOPER_ID_APPLICATION="Developer ID Application: …" \
APPLE_NOTARY_KEYCHAIN_PROFILE="Bear-notary" \
./scripts/build.py --macos-release
```

or provide `APPLE_ID`, `APPLE_TEAM_ID`, and `APPLE_APP_PASSWORD`. The GitHub
release workflow expects these repository secrets:

- `DEVELOPER_ID_CERTIFICATE_BASE64`
- `DEVELOPER_ID_CERTIFICATE_PASSWORD`
- `APPLE_ID`
- `APPLE_TEAM_ID`
- `APPLE_APP_PASSWORD`

For a local ad-hoc build, use `./scripts/build.py --macos-release --ad-hoc`. The local build writes DMGs to `.release/`; publishing is handled by the release workflow.
