#!/usr/bin/env python3
'''exec' python3 "$0" "$@" # '''
# The first line of code also lets callers run this file with bash.

import argparse
from datetime import datetime, timezone
from html.parser import HTMLParser
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import unquote, urljoin, urlsplit
import xml.etree.ElementTree as ET

if __package__:
    from .dmg import create_dmg, verify_dmg
else:
    from dmg import create_dmg, verify_dmg


ROOT = Path(__file__).resolve().parents[1]
VERSION_SCRIPT = ROOT / "scripts/version.py"
DEFAULT_IMAGE = "registry.cn-hangzhou.aliyuncs.com/iuxt/bear"
SITE_BASE = "https://bear.babudiu.com/"
SITE_OUTPUT = ROOT / "website/public"
INSTALL_ROOT = Path("/Applications")
BUNDLE_ID = "iuxt.bear"
RELEASES_URL = "https://github.com/iuxt/Bear/releases"
ARCHITECTURES = ("arm64", "x86_64")
RELEASE_TARGETS = (*ARCHITECTURES, "universal")
SPARKLE_PUBLIC_KEY = "lCmswn3H2zQkr/kzH3ihiN0R6l9xYURgdZ3DB55BJIw="
MACOS_DEPLOYMENT_TARGET = "14.0"
MIN_MACOS_SDK = 26


def run(*command, env=None):
    subprocess.run(command, cwd=ROOT, env=env, check=True)


def output(*command, env=None):
    return subprocess.check_output(command, cwd=ROOT, env=env, text=True).strip()


def project_version(check):
    script = (sys.executable, VERSION_SCRIPT)
    if check:
        run(*script, "check")
    return output(*script, "get")


def local_platform():
    platform = output("docker", "info", "--format", "{{.OSType}}/{{.Architecture}}")
    aliases = {"linux/aarch64": "linux/arm64", "linux/x86_64": "linux/amd64"}
    return aliases.get(platform, platform)


def docker_build(version, args):
    platforms = args.platform
    if platforms is None:
        platforms = "linux/amd64,linux/arm64" if args.push else local_platform()
    print(f"Building Bear {version} for {platforms}", flush=True)
    run(
        "docker", "buildx", "build",
        "--file", "website/Dockerfile",
        "--platform", platforms,
        "--build-arg", f"VERSION={version}",
        "--tag", f"{args.image_prefix.rstrip('/')}:{version}",
        "--push" if args.push else "--load",
        ".",
    )


def package_icon(resources, minimum_version):
    # /usr/bin/actool can be a shim even when only Command Line Tools are installed.
    if subprocess.run(("xcrun", "--find", "actool"), capture_output=True).returncode:
        shutil.copy2(ROOT / "Sources/Resources/AppIcon.icns", resources)
        return {"CFBundleIconFile": "AppIcon"}

    with tempfile.TemporaryDirectory() as temporary:
        partial = Path(temporary) / "icon.plist"
        run("xcrun", "actool", ROOT / "Sources/Resources/AppIcon.icon",
            "--compile", resources, "--platform", "macosx", "--target-device", "mac",
            "--minimum-deployment-target", minimum_version, "--app-icon", "AppIcon",
            "--output-partial-info-plist", partial, "--output-format", "human-readable-text",
            "--warnings", "--errors")
        return plistlib.loads(partial.read_bytes())


def package_app(bundle, binary_dir, version, build_number, sparkle, arch, thin_builds=None):
    contents = bundle / "Contents"
    executable = contents / "MacOS/Bear"
    executable.parent.mkdir(parents=True)
    resources = contents / "Resources"
    resources.mkdir()
    if arch == "universal":
        binaries = [thin_builds[target][0] / "BearApp" for target in ARCHITECTURES]
        run("lipo", "-create", *binaries, "-output", executable)
        for binary in (executable, binary_dir / "Sparkle.framework/Sparkle"):
            if set(output("lipo", "-archs", binary).split()) != set(ARCHITECTURES):
                raise ValueError(f"Missing Universal architecture in {binary}")
    else:
        shutil.copy2(binary_dir / "BearApp", executable)
    shutil.copytree(binary_dir / "Sparkle.framework", contents / "Frameworks/Sparkle.framework",
                    symlinks=True)
    shutil.copy2(sparkle / "LICENSE", resources / "Sparkle-LICENSE.txt")
    for resource_bundle in binary_dir.glob("*.bundle"):
        shutil.copytree(resource_bundle, resources / resource_bundle.name, symlinks=True)
    info = {
        "CFBundleName": "Bear",
        "CFBundleDisplayName": "Bear",
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleVersion": build_number,
        "CFBundleShortVersionString": version,
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "Bear",
        "CFBundleDevelopmentRegion": "en",
        "CFBundleInfoDictionaryVersion": "6.0",
        "LSMinimumSystemVersion": MACOS_DEPLOYMENT_TARGET,
        "LSApplicationCategoryType": "public.app-category.developer-tools",
        "NSPrincipalClass": "NSApplication",
        "NSSupportsAutomaticTermination": True,
        "NSSupportsSuddenTermination": False,
        "LSUIElement": False,
        "CFBundleLocalizations": ["en", "zh-Hans"],
        "SUFeedURL": f"{RELEASES_URL}/latest/download/appcast-{arch}.xml",
        # Reserve Sparkle's scrolling notes pane while Bear fetches the GitHub release.
        "SUShowReleaseNotes": True,
        "SUPublicEDKey": SPARKLE_PUBLIC_KEY,
        "SURequireSignedFeed": True,
        "SURequireFeedBundleIdentifier": True,
        "SUVerifyUpdateBeforeExtraction": True,
        "SUAllowsPackageUpdates": False,
        "SUEnableAutomaticChecks": True,
        "SUScheduledCheckInterval": 86400,
        "SUAutomaticallyUpdate": True,
    }
    info.update(package_icon(resources, info["LSMinimumSystemVersion"]))
    with (contents / "Info.plist").open("wb") as plist:
        plistlib.dump(info, plist)


def verify_macos_versions(executable, sdk):
    commands = output("xcrun", "otool", "-l", executable)
    versions = re.search(r"cmd LC_BUILD_VERSION\s+cmdsize \d+\s+platform \S+\s+"
                         r"minos ([\d.]+)\s+sdk ([\d.]+)", commands)
    if not versions:
        raise ValueError(f"Missing LC_BUILD_VERSION in {executable}")
    minimum, linked_sdk = versions.groups()
    if minimum != MACOS_DEPLOYMENT_TARGET or linked_sdk != sdk:
        raise ValueError(f"{executable}: expected macOS {MACOS_DEPLOYMENT_TARGET} / SDK {sdk}, "
                         f"found macOS {minimum} / SDK {linked_sdk}")
    print(f"Verified {executable.name}: macOS {minimum}, SDK {linked_sdk}", flush=True)


def build_macos_binary(build_dir, arch, env):
    sdk = output("xcrun", "--sdk", "macosx", "--show-sdk-version", env=env)
    if int(sdk.split(".")[0]) < MIN_MACOS_SDK:
        raise ValueError(f"Bear requires macOS SDK {MIN_MACOS_SDK} or newer, found {sdk}")
    command = ["swift", "build", "--configuration", "release", "--product", "BearApp",
               "--build-path", build_dir]
    # Swift Build can record the deployment target as the SDK, which makes
    # macOS use the legacy menu bar window appearance even on a new OS.
    for flag in ("-platform_version", "macos", MACOS_DEPLOYMENT_TARGET, sdk,
                 "-rpath", "@executable_path/../Frameworks"):
        command.extend(("-Xlinker", flag))
    if arch:
        command.extend(("--arch", arch))
    run(*command, env=env)
    binary_dir = Path(output(*command, "--show-bin-path", env=env))
    binary = binary_dir / "BearApp"
    verify_macos_versions(binary, sdk)
    actual_arch = output("lipo", "-archs", binary)
    if actual_arch not in ARCHITECTURES or (arch and actual_arch != arch):
        raise ValueError(f"Unexpected BearApp architecture: {actual_arch}")
    return actual_arch, binary_dir


def build_macos_app(bundle, build_dir, version, build_number, *, arch=None, identity=None, env=None,
                    thin_builds=None, development=False):
    if arch == "universal":
        # Reuse this release's verified slices before signing. SwiftPM resources
        # are shared and Sparkle ships as a Universal framework.
        binary_dir, sparkle = thin_builds["arm64"]
    else:
        arch, binary_dir = build_macos_binary(build_dir, arch, env)
        sparkle = build_dir / "artifacts/sparkle/Sparkle"
    package_app(bundle, binary_dir, version, build_number, sparkle, arch, thin_builds)

    # Sign nested code inside out, preserving the downloader's sandbox entitlements.
    signing_options = ()
    if identity:
        signing_options = ("--timestamp=none",) if development else ("--options", "runtime", "--timestamp")
    sign = ("codesign", "--force", *signing_options, "--sign", identity or "-")
    framework = bundle / "Contents/Frameworks/Sparkle.framework"
    helpers = framework / "Versions/Current"
    run(*sign, helpers / "XPCServices/Installer.xpc")
    run(*sign, "--preserve-metadata=entitlements", helpers / "XPCServices/Downloader.xpc")
    for target in (helpers / "Autoupdate", helpers / "Updater.app", framework, bundle):
        run(*sign, target)
    run("codesign", "--verify", "--deep", "--strict", bundle)
    return binary_dir, sparkle


def stop_local_app(destination):
    # SIGTERM lets the app shut down child processes and save before replacement.
    executable = destination / "Contents/MacOS/Bear"
    match = ("-f", "-u", str(os.geteuid()), "^" + re.escape(str(executable)) + r"([[:space:]]|$)")
    stopped = subprocess.run(("pkill", "-TERM", *match), cwd=ROOT).returncode
    if stopped == 1:
        return
    if stopped:
        raise OSError("Could not stop the running Bear app")

    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        running = subprocess.run(("pgrep", *match), cwd=ROOT, stdout=subprocess.DEVNULL).returncode
        if running == 1:
            return
        if running:
            raise OSError("Could not check whether Bear has stopped")
        time.sleep(0.1)
    raise OSError("Bear did not stop within 15 seconds")


def install_app(bundle):
    destination = INSTALL_ROOT / "Bear.app"
    admin = () if os.access(INSTALL_ROOT, os.W_OK) else ("sudo",)
    if admin:
        run(*admin, "-v")

    staging = Path(output(*admin, "mktemp", "-d", INSTALL_ROOT / ".Bear-install.XXXXXX"))
    staged_app = staging / destination.name
    backup = staging / "Previous.app"
    keep_backup = False
    try:
        run(*admin, "chmod", "755", staging)
        run(*admin, "ditto", bundle, staged_app)
        run("codesign", "--verify", "--deep", "--strict", staged_app)
        if os.path.lexists(destination):
            # A different application may also be installed as Bear.app.
            with (destination / "Contents/Info.plist").open("rb") as existing:
                if destination.is_symlink() or plistlib.load(existing).get("CFBundleIdentifier") != BUNDLE_ID:
                    raise OSError(f"Another application occupies {destination}")
            stop_local_app(destination)
            run(*admin, "mv", destination, backup)
        run(*admin, "mv", staged_app, destination)
    except BaseException:
        if os.path.lexists(backup):
            try:
                if os.path.lexists(destination):
                    raise OSError(f"Installation path is occupied: {destination}")
                run(*admin, "mv", backup, destination)
            except (OSError, subprocess.CalledProcessError) as error:
                keep_backup = True
                raise OSError(f"Could not restore the previous app. Backup: {backup}") from error
        raise
    finally:
        if not keep_backup:
            if admin:
                run(*admin, "rm", "-rf", staging)
            else:
                shutil.rmtree(staging)
    return destination


def macos_build_number():
    # Sparkle compares CFBundleVersion across local installs and CI releases.
    return datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S")


def local_signing_identity():
    identity = os.environ.get("BEAR_LOCAL_SIGN_IDENTITY")
    if identity is None:
        try:
            identity = (ROOT / ".dev-build/signing-identity").read_text()
        except FileNotFoundError:
            return None
    identity = identity.strip()
    if not identity or identity == "-":
        raise ValueError("Specify a local signing identity or remove the setting for ad-hoc signing")
    return identity


def macos_local(version, *, dmg=False):
    if sys.platform != "darwin":
        raise ValueError("Building Bear requires macOS and Xcode")
    identity = local_signing_identity()
    if dmg and not identity:
        raise ValueError("Set BEAR_LOCAL_SIGN_IDENTITY or .dev-build/signing-identity to sign a local DMG")
    with tempfile.TemporaryDirectory(prefix="bear-local-") as temporary:
        work = Path(temporary)
        scratch = work / "tmp"
        scratch.mkdir()
        env = {**os.environ, "TMPDIR": str(scratch)}
        bundle = work / "source" / "Bear.app"
        build_macos_app(bundle, work / "build", version, macos_build_number(),
                        env=env, identity=identity, development=True)
        if dmg:
            volume = f"Bear {version}"
            image = work / f"Bear-{version}-{os.uname().machine}-local.dmg"
            create_dmg(bundle, image, volume)
            run("codesign", "--force", "--timestamp=none", "--sign", identity, image)
            run("codesign", "--verify", "--strict", image)
            verify_dmg(image, volume)
            output_dir = ROOT / ".dev-build"
            output_dir.mkdir(exist_ok=True)
            print(image.replace(output_dir / image.name))
            return
        destination = install_app(bundle)
    run("open", destination)
    print(f"Installed and opened {destination}")


def signing_credentials():
    identity = os.environ.get("DEVELOPER_ID_APPLICATION")
    if not identity:
        identities = output("security", "find-identity", "-v", "-p", "codesigning")
        match = re.search(r'"(Developer ID Application:[^"]+)"', identities)
        if not match:
            raise ValueError("Developer ID Application certificate is missing; use --ad-hoc for ad-hoc signing")
        identity = match[1]

    profile = os.environ.get("APPLE_NOTARY_KEYCHAIN_PROFILE")
    if profile:
        return identity, ["--keychain-profile", profile]

    auth = []
    for name, option in (("APPLE_ID", "--apple-id"), ("APPLE_TEAM_ID", "--team-id"),
                         ("APPLE_APP_PASSWORD", "--password")):
        value = os.environ.get(name)
        if not value:
            raise ValueError(f"Set {name} or APPLE_NOTARY_KEYCHAIN_PROFILE for notarization")
        auth.extend((option, value))
    return identity, auth


def notarize(artifact, staple_target, auth, *assessment):
    run("xcrun", "notarytool", "submit", artifact, *auth, "--wait")
    run("xcrun", "stapler", "staple", staple_target)
    run("xcrun", "stapler", "validate", staple_target)
    run("spctl", "--assess", *assessment, staple_target)


def macos_release(version, ad_hoc, *, development=False):
    if sys.platform != "darwin":
        raise ValueError("macOS release builds require macOS and Xcode")
    if development:
        identity, auth = local_signing_identity(), []
        if not identity:
            raise ValueError("Development signing requires a configured signing identity")
    elif ad_hoc:
        identity, auth = None, []
    else:
        identity, auth = signing_credentials()
    build_number = macos_build_number()
    release_dir = ROOT / ".release"
    release_dir.mkdir(exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="package-", dir=release_dir) as temporary:
        staging = Path(temporary)
        volume = f"Bear {version}"
        thin_builds = {}
        images = []
        for arch in RELEASE_TARGETS:
            bundle = staging / arch / "Bear.app"
            thin_builds[arch] = build_macos_app(
                bundle, release_dir / arch / "build", version, build_number,
                arch=arch, identity=identity, thin_builds=thin_builds, development=development)
            if auth:
                archive = staging / f"notarization-{arch}.zip"
                run("ditto", "-c", "-k", "--keepParent", bundle, archive)
                notarize(archive, bundle, auth, "--type", "execute", "--verbose=2")

            dmg = staging / f"Bear-{version}-{arch}.dmg"
            create_dmg(bundle, dmg, volume)
            if identity:
                timestamp = "--timestamp=none" if development else "--timestamp"
                run("codesign", "--force", timestamp, "--sign", identity, dmg)
                run("codesign", "--verify", "--strict", dmg)
            if auth:
                notarize(dmg, dmg, auth, "--type", "open", "--context", "context:primary-signature", "--verbose=2")
            verify_dmg(dmg, volume)
            images.append(dmg.name)

        # Publish only after all final (including stapled) images have passed.
        with (staging / "SHA256SUMS").open("wb") as sums:
            subprocess.run(["shasum", "-a", "256", *images], cwd=staging, stdout=sums, check=True)
        for name in (*images, "SHA256SUMS"):
            print((staging / name).replace(release_dir / name))


def sparkle_appcasts(version):
    # Keep the key out of compiler subprocesses, command lines and temporary files.
    if sys.stdin.isatty() or not (key := sys.stdin.buffer.read().strip()):
        raise ValueError("Provide the Sparkle private key on standard input")
    release_dir = ROOT / ".release"
    tools = release_dir / "arm64/build/artifacts/sparkle/Sparkle/bin"
    prefix = f"{RELEASES_URL}/download/{version}/"
    namespace = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
    with tempfile.TemporaryDirectory(prefix="sparkle-", dir=release_dir) as temporary:
        staging = Path(temporary)
        # generate_appcast rejects duplicate CFBundleVersions even across feeds.
        for arch in RELEASE_TARGETS:
            folder = staging / arch
            folder.mkdir()
            dmg = folder / f"Bear-{version}-{arch}.dmg"
            os.link(release_dir / dmg.name, dmg)
            subprocess.run([tools / "generate_appcast", "--ed-key-file", "-",
                            "--download-url-prefix", prefix, folder], input=key, check=True)

            # A mismatched key can produce a feed without an enclosure signature.
            feed = folder / f"appcast-{arch}.xml"
            channel = ET.parse(feed).find("channel")
            enclosure = channel.find("item/enclosure") if channel is not None else None
            if (enclosure is None or not enclosure.get(namespace + "edSignature")
                    or enclosure.get("url") != prefix + dmg.name
                    or enclosure.get("length") != str(dmg.stat().st_size)
                    or channel.findtext(namespace + "bundleIdentifier") != BUNDLE_ID
                    or channel.findtext("item/" + namespace + "shortVersionString") != version):
                raise ValueError(f"Invalid Sparkle feed or signing key for {dmg.name}")
            verify = [tools / "sign_update", "--verify", "--ed-key-file", "-"]
            subprocess.run([*verify, feed], input=key, check=True)
            subprocess.run([*verify, dmg, enclosure.get(namespace + "edSignature")], input=key, check=True)
        for arch in RELEASE_TARGETS:
            feed = staging / arch / f"appcast-{arch}.xml"
            print(feed.replace(release_dir / feed.name))


class Page(HTMLParser):
    def __init__(self, source):
        super().__init__()
        self.links = []
        self.ids = set()
        self.h1s = 0
        self.feed(source.read_text())

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if 'id' in attrs:
            self.ids.add(attrs['id'])
        self.h1s += tag == 'h1'
        for attr in ('href', 'src'):
            if attrs.get(attr):
                self.links.append(attrs[attr])


def check_website():
    errors = []
    base = urlsplit(SITE_BASE)
    for name in ('index.html', 'en/index.html', '404.html', 'guide/index.html', 'icon.png', 'sitemap.xml', 'robots.txt'):
        if not (SITE_OUTPUT / name).is_file():
            errors.append(f'Missing output: {name}')
    # The retained multilingual guide is checked for local links as well.
    pages = {p: Page(p) for p in SITE_OUTPUT.rglob('*.html')}
    for source, page in pages.items():
        if source.relative_to(SITE_OUTPUT).as_posix() in ('index.html', 'en/index.html') and page.h1s != 1:
            errors.append(f'{source}: expected exactly one h1')
        source_url = urljoin(SITE_BASE, source.relative_to(SITE_OUTPUT).as_posix())
        for link in page.links:
            target = urlsplit(urljoin(source_url, link))
            if target.netloc != base.netloc:
                continue
            if not target.path.startswith(base.path):
                errors.append(f'{source.name}: link escapes project path: {link}')
                continue
            local = SITE_OUTPUT / unquote(target.path.removeprefix(base.path)).lstrip('/')
            if local.is_dir():
                local /= 'index.html'
            if not local.is_file():
                errors.append(f'{source.name}: broken local link: {link}')
            elif target.fragment and local in pages and unquote(target.fragment) not in pages[local].ids:
                errors.append(f'{source.name}: missing anchor: {link}')
    if errors:
        raise ValueError('\n'.join(errors))
    print(f'Website checks passed: {len(pages)} HTML files, local assets, and anchors.')


def main():
    parser = argparse.ArgumentParser(description="Build the Bear website image or macOS release artifacts.")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--macos-release", action="store_true", help="build Apple Silicon, Intel and Universal DMGs")
    modes.add_argument("--sparkle-appcasts", action="store_true",
                       help="sign the release DMGs and feeds with a Sparkle key from stdin")
    modes.add_argument("--install-macos", action="store_true", help="build, install, and open Bear on this Mac")
    modes.add_argument("--local-dmg", action="store_true", help="create a locally signed DMG without installing")
    modes.add_argument("--check-website", action="store_true", help="validate the generated Hugo website")
    parser.add_argument("--push", action="store_true", help="push the website image to the registry")
    parser.add_argument("--platform", metavar="LIST", help="comma-separated Docker target platforms")
    parser.add_argument("--image-prefix", metavar="P", default=DEFAULT_IMAGE,
                        help=f"image repository without a tag (default: {DEFAULT_IMAGE})")
    parser.add_argument("--no-check", action="store_true", help="skip version consistency checks")
    signing = parser.add_mutually_exclusive_group()
    signing.add_argument("--development", action="store_true", help="sign macOS DMGs for development without notarization")
    signing.add_argument("--ad-hoc", action="store_true", help="use ad-hoc signing for macOS release artifacts")
    args = parser.parse_args()
    if (args.ad_hoc or args.development) and not args.macos_release:
        parser.error("--ad-hoc and --development require --macos-release")
    if (args.macos_release or args.sparkle_appcasts or args.install_macos or args.local_dmg or args.check_website) and (
        args.push or args.platform is not None or args.image_prefix != DEFAULT_IMAGE
    ):
        parser.error("--push, --platform and --image-prefix apply to Docker builds")

    try:
        version = project_version(check=not args.no_check)
        if args.check_website:
            check_website()
        elif args.macos_release:
            macos_release(version, args.ad_hoc, development=args.development)
        elif args.sparkle_appcasts:
            sparkle_appcasts(version)
        elif args.install_macos or args.local_dmg:
            macos_local(version, dmg=args.local_dmg)
        else:
            docker_build(version, args)
        return 0
    except subprocess.CalledProcessError as error:
        return error.returncode
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    sys.exit(main())
