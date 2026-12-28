#!/bin/bash
# Run on a fresh GitHub-hosted macOS runner. Only the selected certificate
# goes into the temporary keychain, never the Sparkle update key.
set -euo pipefail
umask 077

if [[ -n "$ID_P12" && -n "$ID_PASSWORD" && -n "$APPLE_ID" && -n "$APPLE_TEAM_ID" && -n "$APPLE_APP_PASSWORD" ]]; then
    mode=signed
    prefix="Developer ID Application:"
    identity_variable=DEVELOPER_ID_APPLICATION
    certificate="$ID_P12"
    password="$ID_PASSWORD"
elif [[ -n "$DEV_P12" && -n "$DEV_PASSWORD" ]]; then
    mode=development
    prefix="Apple Development:"
    identity_variable=BEAR_LOCAL_SIGN_IDENTITY
    certificate="$DEV_P12"
    password="$DEV_PASSWORD"
elif [[ -n "$DEV_P12$DEV_PASSWORD$ID_P12$ID_PASSWORD$APPLE_ID$APPLE_TEAM_ID$APPLE_APP_PASSWORD" || "$VERIFY_ONLY" == true ]]; then
    echo "::error::Incomplete signing configuration. Check the bear-signing environment and notarization secrets."
    exit 1
else
    echo "::warning::No Apple credentials configured. Building ad-hoc DMGs."
    echo "BEAR_SIGNING_MODE=adhoc" >> "$GITHUB_ENV"
    exit 0
fi
unset ID_P12 ID_PASSWORD DEV_P12 DEV_PASSWORD APPLE_ID APPLE_TEAM_ID APPLE_APP_PASSWORD

keychain="$RUNNER_TEMP/bear-signing.keychain-db"
p12="$RUNNER_TEMP/bear-signing.p12"
trap 'rm -f "$p12"' EXIT
keychain_password="$(uuidgen)"
printf '%s' "$certificate" | base64 --decode > "$p12"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$p12" -k "$keychain" -P "$password" -T /usr/bin/codesign
rm -f "$p12"
if [[ "$mode" == development ]]; then
    # Apple Development uses WWDR G3. Some runner keychains lack it.
    intermediate="$(xcode-select -p)/../SharedFrameworks/DVTFoundation.framework/Versions/A/Resources/AppleWWDRCA-2030.cer"
    if [[ -f "$intermediate" ]] && ! security find-certificate -c 'Apple Worldwide Developer Relations' "$keychain" >/dev/null 2>&1; then
        security add-certificates -k "$keychain" "$intermediate"
    fi
fi
security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain" login.keychain-db

identity="$(security find-identity -v -p codesigning "$keychain" |
    awk -v prefix="$prefix" 'index($0, "\"" prefix) {print $2}')"
if [[ ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "::error::Expected one valid $prefix signing identity in the imported PKCS#12."
    exit 1
fi
echo "Signing mode: $mode, certificate fingerprint: $identity"
echo "BEAR_SIGNING_MODE=$mode" >> "$GITHUB_ENV"
echo "$identity_variable=$identity" >> "$GITHUB_ENV"
