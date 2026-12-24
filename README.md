# mtp-mount

Mount any device that exposes its storage over **MTP over USB** (Android
phones, GPS units, cameras, music players, e-readers) as a browsable macOS
volume, using Apple's **File Provider** API. No kernel extension, no reboot:
the device appears in Finder's sidebar under Locations and under
`~/Library/CloudStorage/`, and works from the Terminal (`ls`, `cp`, `rsync`).
Device I/O is a self-contained PTP/MTP implementation over Apple's
**IOUSBHost**, with no libmtp and no third-party dependencies.

Requires an Apple Silicon Mac on macOS 14 Sonoma or later.

## Install

```sh
brew install --cask henrik242/brew/mtp-mount
```

Or download `MtpMount-x.y.z.dmg` from [Releases](../../releases/latest) and
drag **MtpMount** to **Applications** (it must run from there).

1. Open MtpMount. It installs a small helper, lives in the menu bar and
   shows its window until setup is done.
2. Connect the device with a USB data cable and unlock it. On an Android
   phone, tap the USB notification and choose **File transfer**.
3. Allow MtpMount in Finder. macOS asks once before an app can add a
   location to Finder, as with Dropbox or Google Drive. When you connect your
   first device, MtpMount brings up its window with a button for the next step.
   - **macOS 15 and later**: the button opens **System Settings → General →
     Login Items & Extensions**. There, under **Extensions**, click ⓘ next to
     MtpMount (if it's not there, look under **File Providers**) and turn on
     **File Provider**.
   - **macOS 14**: the button opens the location in Finder. Click **Enable**
     at the top of the window.

   The device then opens in Finder and appears in the sidebar under its own
   name (e.g. "Galaxy S25"; on macOS 14, under "MtpMount").

## Usage

Copy files on and off the device, and create, rename, move and delete files
and folders. Changes made on the device while it's connected show up in Finder
within a few seconds.

- If a device reports several storage areas, Finder shows them side by side
  as **Phone — Internal Storage** and **Phone — SD Card**, for example.
  Open either location in Finder or choose **Show in Finder** beside it in
  MtpMount. Both stay connected, so you can copy files between them.
- You can connect several devices at once. Unplugging a device removes its
  locations until you reconnect it.
- Cameras are left to Photos and Image Capture: a device whose storage is all
  camera file system (DCF) is released right away.
- No in-place edits (MTP has no partial writes): copy the file to your Mac,
  edit it, copy it back.

### Troubleshooting

- **"Device is in use by another app"**: quit Android File Transfer, OpenMTP
  and any maker's sync app. If Image Capture or Photos opens when you plug the
  device in, open Image Capture, select the device and set "Connecting this
  device opens" to **No application**. Then reconnect.
- **"No device connected"** although it's plugged in: use a data cable (not
  charge-only), unlock the device, choose **File transfer** on a phone, and
  try another port or cable.
- **The device doesn't appear in Finder**: check MtpMount is allowed in Finder
  (Install step 3),
  open MtpMount with the device attached, then try **Troubleshooting → Reset**.
- **"The MtpMount helper isn't running"**: **Troubleshooting → Reinstall helper**.
- **Finder shows stale contents**: **Troubleshooting → Refresh Finder**.

### Uninstall

If you installed with Homebrew, run `brew uninstall --zap --cask mtp-mount`.
Otherwise open MtpMount and choose **Troubleshooting → Uninstall…**. Either
way MtpMount removes its helper, Finder locations, extension data and
settings, and unregisters itself so it no longer shows under Login Items &
Extensions. **Uninstall…** also moves the app to the Trash.

## Architecture

```
MtpMount.app                        container app (NOT sandboxed): registers the
  │                                 File Provider domain and installs the helper
  ├─ Contents/PlugIns/
  │    MtpMountFileProvider.appex    sandboxed replicated File Provider extension;
  │                                  all device I/O goes over XPC to the helper
  └─ Contents/MacOS/
       mtpmount-agent               non-sandboxed helper owning the IOUSBHost
                                    USB session; vends a launchd mach XPC service
```

The app installs the helper as a per-user LaunchAgent and `launchctl
bootstrap`s it; launchd starts it on demand when the extension looks up its
mach service. (We drive launchd directly because BTM won't let `SMAppService`
register a non-sandboxed helper.)

The helper reads MTP folders on demand (`GetObjectHandles` + `GetObjectInfo`,
uncached). Downloads stream the object (`GetObject`/`GetPartialObject`) into a
file descriptor the extension passes over XPC; uploads do the reverse with
`SendObject`. Progress and cancellation travel as `NSProgress`.

Each storage area gets a File Provider domain. Devices with one area keep
their device name and USB serial key. For devices with several areas, the
helper adds the storage label to the name and the MTP storage ID to the key.
All areas on a device share one USB session, with requests processed in order.
The helper watches USB hotplug via IOKit and storage changes via MTP. It adds
and removes domains as needed, launching the app in the background with
`--sync-domains` if the system won't let the helper do it.

MTP object handles are only valid within one USB session, so a domain's sync
anchor is the device serial, a session id, and a position in a journal of the
device's MTP events (object added/removed), polled once a second. Changes are
reported to Finder item by item; a new session means a full re-enumeration.
Operations on an existing item first check it still matches the version Finder
based the change on.

## Build

Requires the latest Xcode,
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) and
an Apple Developer account signed into Xcode. The Xcode project is generated
from `project.yml` and is git-ignored.

```sh
xcodegen generate
xcodebuild -project MtpMount.xcodeproj -scheme MtpMount -configuration Debug \
  -derivedDataPath build build
cp -R build/Build/Products/Debug/MtpMount.app /Applications/
open /Applications/MtpMount.app
```

Then allow MtpMount in Finder as in [Install](#install).

## Packaging & notarization

Both scripts under `scripts/` are configured by environment variables and
auto-detect the Developer ID identity.

- `scripts/bundle-and-sign.sh <app> [--timestamp]` ships the license and
  re-signs everything inside-out with Developer ID and the hardened runtime.
  Config: `SIGN_IDENTITY`, `AGENT_NAME`.
- `scripts/make-dmg.sh <app> [out.dmg] [--notarize]` builds a compressed DMG
  with an `/Applications` drag target, signs it, and optionally notarizes and
  staples it. Config: `SIGN_IDENTITY`, `VOLNAME`, and either `NOTARY_PROFILE`
  (a `notarytool store-credentials` profile) or `NOTARY_KEY` + `NOTARY_KEY_ID`
  + `NOTARY_ISSUER` (an ASC API key).

```sh
xcodebuild -project MtpMount.xcodeproj -scheme MtpMount -configuration Release \
  -derivedDataPath build-release build
APP=build-release/Build/Products/Release/MtpMount.app

scripts/bundle-and-sign.sh "$APP" --timestamp

export NOTARY_KEY=/path/to/AuthKey_XXXX.p8 NOTARY_KEY_ID=XXXX NOTARY_ISSUER=<uuid>
scripts/make-dmg.sh "$APP" dist/MtpMount-0.2.8.dmg --notarize
```

The result passes `spctl -a -t open --context context:primary-signature`.

## Continuous integration

`.github/workflows/ci.yml` runs on an Apple Silicon runner (`macos-26`):

- **build**: on every push/PR, an unsigned compile check (no secrets) that
  also checks every binary's minimum macOS against `project.yml`.
- **smoke**: launches that build on `macos-15`, the oldest hosted Apple Silicon
  image, and fails if it crashes.
- **release**: on a `v*` tag, builds Release, runs both scripts, and attaches
  the signed, notarized, stapled DMG to the GitHub Release. It runs only when
  the signing secrets are present and imports them into a temporary keychain
  that is deleted afterward.

| Secret | What |
| --- | --- |
| `DEVELOPER_ID_CERT_P12_BASE64` | base64 of the Developer ID Application cert + key (`.p12`) |
| `DEVELOPER_ID_CERT_PASSWORD` | the `.p12` export password |
| `PROVISIONING_PROFILE_APP_BASE64` | base64 of the app's `.provisionprofile` |
| `PROVISIONING_PROFILE_EXT_BASE64` | base64 of the extension's `.provisionprofile` |
| `NOTARY_KEY_P8_BASE64` | base64 of the ASC API key (`.p8`) |
| `NOTARY_KEY_ID` / `NOTARY_ISSUER` | ASC API key id and issuer UUID |

Base64 a file with `base64 -i file -o -`.

## Signing notes

Developer ID manual signing (team `358L7UXVJ4`) against provisioning profiles
created via the App Store Connect API. A File Provider extension **requires**
a provisioning profile (for `com.apple.application-identifier`); bare
Developer ID signing fails. Only the extension is sandboxed; the container app
isn't, so it can install the helper LaunchAgent. Another team must change the
team id and `no.synth.mtpmount*` bundle ids in `project.yml`, the
`*.entitlements` files, and `Shared/*.swift` (`MtpAgentConfig.teamID`).

The helper only accepts XPC connections from the app and extension signed by
this team, and the extension only talks to a helper signed by it, so unsigned
or differently signed local builds can't talk to each other.

## License

GNU General Public License, version 2 or (at your option) any later version.
See [`LICENSE`](LICENSE). The license text ships inside the app
(`Contents/Resources/Licenses`).
