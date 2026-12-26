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

Use `./build.sh` for local installs and `./scripts/build.py --macos-release`
for DMGs. Both pass the macOS 14.0 deployment target and the active macOS
SDK version (26 or later) to the linker and verify them before signing.
With some Swift toolchains, a plain `swift build` records 14.0 for both
values, causing macOS to display the older menu bar window style.

## Sparkle updates

Both architectures require the same `SPARKLE_PRIVATE_KEY` Actions secret.
Store the contents of the exported Sparkle key file directly, without another
round of Base64 encoding. Keep the file outside the repository. The matching
public key is embedded by `scripts/build.py`. Keep the key pair stable across
releases so earlier installations can verify new updates.

The release job signs the final DMGs and their feeds after any notarization.
It verifies the signatures and download URLs before publishing the four assets.
Each app reads `appcast-arm64.xml` or `appcast-x86_64.xml` from the latest
GitHub Release. Each feed points to its own versioned DMG. Publish all four
assets together and regenerate the feeds if the DMGs change.

To test the same flow locally, run the following from the repository root.

```bash
./scripts/build.py --macos-release --ad-hoc
./scripts/build.py --sparkle-appcasts < "/path/to/exported-sparkle.key"
```

The output is in `.release/`. Local installs with `./build.sh` only need the
public key. The first release with Sparkle requires a manual install for users
of 1.0.0. Subsequent releases use the UTC build number for update comparisons.

## Apple signing and notarization

The release workflow supports two modes:

- With Apple credentials, releases use a **Developer ID Application**
  certificate and are notarized and stapled by Apple.
- Without Apple credentials, the workflow falls back to ad-hoc signing and
  still publishes both DMGs. Gatekeeper may require users to explicitly approve
  these builds on first launch.

To build both DMGs locally, import the certificate and either store notarization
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

If the Apple secrets are incomplete, GitHub Actions selects ad-hoc mode automatically.
For a local ad-hoc build, use `./scripts/build.py --macos-release --ad-hoc`. The local build writes DMGs to `.release/`; publishing is handled by the release workflow.
