# Ad hoc signing (`apple-dev-adhoc-sign`)

`apple-dev-adhoc-sign` signs a built iOS app for ad hoc distribution on Linux, as
Xcode's "Ad Hoc" export does on a Mac. It writes the signed `.app`, an `.ipa`, and
an `itms-services` `manifest.plist` for installing from a web page. It uses
`rcodesign` and runs anywhere Nix does; it does not need the `apple-dev` shell.

```sh
nix run github:m9tdev/nix-apple-dev#adhoc-sign -- --help
# or, inside apple-dev:
apple-dev-adhoc-sign --help
```

## What you need

- The iOS Distribution certificate with its private key, as a `.p12`, and a file
  with its password (one line; a trailing newline is ignored). Both encryption
  schemes work: the legacy 3DES one that Keychain Access and Expo produce, and
  the AES one of OpenSSL 3 (which `rcodesign` alone can't read).
- An ad hoc provisioning profile for each app and extension (bundle id). The
  profiles must name that certificate and list the devices.
- Each target's `.entitlements` file, the one its `CODE_SIGN_ENTITLEMENTS` build
  setting names (for example `ios/MyApp/MyApp.entitlements` after `expo prebuild`).

Keep the `.p12` and its password in files only you can read (mode 600), outside any
repository and outside the Nix store (everything there is world-readable).

## Sign

```sh
apple-dev-adhoc-sign sign ios/build/xcbuild/Build/Products/Release-iphoneos/MyApp.app \
  --p12-file ~/.config/signing/dist.p12 --p12-password-file ~/.config/signing/dist.p12.pass \
  --profiles-dir profiles/ \
  --entitlements com.example.app=ios/MyApp/MyApp.entitlements \
  --entitlements com.example.app.NotificationService=ios/NotificationService/NotificationService.entitlements \
  --output-dir dist/ --ipa-name myapp-1.2.3.ipa \
  --ipa-url https://downloads.example.com/myapp-1.2.3.ipa
```

- `--profiles-dir DIR` takes `DIR/<bundle id>.mobileprovision` (what `fetch-profiles`
  writes); `--profile BUNDLE_ID=FILE` names one profile, and wins over the directory.
- `--entitlements BUNDLE_ID=FILE` is needed for every app and extension in the app. A
  target without an `.entitlements` file takes `--no-entitlements BUNDLE_ID`, so a
  forgotten file is an error rather than a silently missing App Group.
- `$(AppIdentifierPrefix)`, `$(TeamIdentifierPrefix)`, `$(DEVELOPMENT_TEAM)` and
  `$(PRODUCT_BUNDLE_IDENTIFIER)` in the entitlements are expanded from the profile and
  the bundle. `--build-setting NAME=VALUE` adds others; an unknown one is an error.
- The output directory gets `MyApp.app` (signed), the `.ipa` (default name: the
  app's) and, with `--ipa-url`, `manifest.plist` (`--manifest-name` to rename;
  `--title`, default the app's display name; optional `--display-image-url` and
  `--full-size-image-url`). The input `.app` is not changed.
- `--json` prints a summary on stdout: the paths, bundle id, version and build, team,
  certificate serial, and each bundle's profile and signed entitlements.

Everything is checked before anything is written; a refused signing leaves no `.ipa`.

Install the `.ipa` with a cable (`pymobiledevice3 apps install dist/myapp-1.2.3.ipa`),
or serve the `.ipa` and `manifest.plist` over https and open
`itms-services://?action=download-manifest&url=https://downloads.example.com/manifest.plist`
on the phone. A device must be in the profiles to install the app.

### Which entitlements each bundle gets

Each app and extension is signed with its own target's entitlements plus its identity
from its profile, as Xcode does:

| Key | Signed value |
|---|---|
| `application-identifier` | the profile's prefix and the bundle id (`TEAMID.com.example.app`) |
| `com.apple.developer.team-identifier` | the profile's team |
| `get-task-allow` | the profile's: `false` for ad hoc (the target's value is ignored) |
| `aps-environment` | the profile's (`production`) if the target asks for push; refused if the profile has no push |
| everything else | the target's value, which the profile must allow |

The profile allows a value when it lists it, or a pattern that matches it (`TEAMID.*`
matches `TEAMID.com.example.app`), or `*`. A key the profile lacks, a value outside
it, or a wildcard in the target is refused: the device would reject the app at
install.

Keychain access groups are the target's list in the target's order. A profile
usually grants `TEAMID.*` and `com.apple.token`. Signing that list as is (as
`sign-dev.sh` does: it copies the profile's entitlements) puts a wildcard where the
app's own group should come first. The first group is where the app's keychain
items go by default, so the app could lose access to items that an Xcode-signed
build saved.

### Order and checks

Frameworks and dylibs are signed first, then extensions (with what they contain),
then the app: each with `rcodesign sign --shallow`, so a parent seals its children
as signed. Apps and extensions get their profile as `embedded.mobileprovision`;
frameworks get no entitlements. No time stamp is requested (as `codesign` does for
iOS apps), so signing works offline.

Afterwards the tool reads every signature back from the Mach-O files and checks
that each file a bundle's `CodeResources` lists still has its sealed hash (a
child signed after its parent fails here), that each executable seals its
`CodeResources`, that the entitlements are the planned ones with the DER form that
iOS 15 and later need, and that apps and extensions are signed with their bundle id.

`apple-dev-adhoc-sign show APP.app` runs the same checks on any signed app and
prints each bundle's profile and entitlements. `rcodesign print-signature-info` shows
the raw signatures.

## Fetch the profiles from App Store Connect

```sh
set -a; . ~/.appstoreconnect/env; set +a     # ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH
apple-dev-adhoc-sign fetch-profiles \
  --bundle-id com.example.app --bundle-id com.example.app.NotificationService \
  --p12-file ~/.config/signing/dist.p12 --p12-password-file ~/.config/signing/dist.p12.pass \
  --entitlements com.example.app=ios/MyApp/MyApp.entitlements \
  --out profiles/
```

It only reads (GET requests): it never creates, changes or deletes certificates,
profiles or devices. For each bundle id it takes the active `IOS_APP_ADHOC`
profiles and keeps those that name the certificate (with `--p12-file`, or
`--certificate-file` for the certificate alone) and allow the given entitlements;
of those, the one with the most devices, then the latest expiry, then the newest.
It prints why it skipped the others. A device added to the team needs new
profiles (made in the developer portal or with the API) before it can install.

## The manifest alone

```sh
apple-dev-adhoc-sign manifest dist/myapp-1.2.3.ipa --ipa-url https://downloads.example.com/myapp-1.2.3.ipa --out manifest.plist
```

## Tests

`nix build .#checks.x86_64-linux.adhoc-sign-tests` (part of `nix flake check`) runs
`adhoc-sign/test_adhoc_sign.py`: the entitlements merge and refusals, profile and
certificate checks, and real signing with `rcodesign` of an app with frameworks, a
dylib and an extension, linked in the build sandbox with `clang` and `ld64.lld`
(no SDK needed), with throwaway certificates and profiles. Outside Nix:
`python3 adhoc-sign/test_adhoc_sign.py` with `cryptography`, and `rcodesign`,
`clang` and `ld64.lld` on `PATH` (the signing tests are skipped without them).

## Limits

- Ad hoc profiles only: development, App Store and enterprise profiles are refused.
- The profile's own signature (Apple's) is not checked here; the device checks it.
- The checks read the first architecture of a universal binary; iOS device builds
  are arm64 only.
