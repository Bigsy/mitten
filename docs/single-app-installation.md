# Single-app installation

The release build contains the native inspector, mitmdump 12.3.2 and the guarded
Network Extension. Copy `Mitten.app` to `/Applications` and open it. Once the current
Network Extension and proxy configuration are approved, opening Mitten starts All Apps
capture automatically unless you deferred capture during setup. Saved captures open offline.

Choose **Capture my traffic**.
If Mitten offers **Install Network Extension…**, click it to continue.
Approve **Mitten Network Extension** in **System Settings → General
→ Login Items & Extensions → Network Extensions**. Choose **Allow**
when macOS asks to add a proxy configuration. The app displays **Starting** during
approval. **Capture → Cancel Capture** stops the attempt. The setup panel offers
retry or System Settings if approval fails.

Open **Capture Setup** on the welcome screen or in the toolbar. The panel shows engine availability, extension status, system routing, HTTPS trust
and the proxy listener. Opening the panel sends no test traffic and changes no
settings. The engine runs its full validation when capture starts. For a
[standalone listener](proxy-listener.md), check that the port matches the one
configured in your client. That mode works with system routing off.

Choosing to install the extension starts a separate, short-lived copy of Mitten.
You can cancel that request while macOS waits for approval.

If the extension helper fails or the engine times out waiting for the extension,
choose **Retry**. If Mitten reports a rejected local connection before the
timeout, retry with the complete signed app. If the message includes a reason
in parentheses, include that wording in your report. It describes a failed
local check. These messages alone cannot tell
you whether macOS denied approval. **Installed and enabled** in Capture Setup
confirms installation. Wait for **Live** to confirm a working connection.

HTTPS trust remains an explicit action in **Capture → HTTPS Certificate…**.
Installing the app or approving its extension does not install a trusted CA.
Client-scoped trust can use **Capture → Public CA Certificate…** instead.

## Remove a remaining extension

On macOS 26, open **System Settings → General → Login Items & Extensions**.
Select **By Category**, then the info button beside **Network Extensions**.
For **Mitten Network Extension**, choose **… → View Details**. Confirm the
bundle ID is `com.hedworth.Mitten.NetworkExtension` using `systemextensionsctl list`.

Turn off the Mitten entry, then choose **… → Delete Extension → Uninstall** for
that entry. Approve the system prompt. Check `systemextensionsctl list` again.
If the entry is waiting to uninstall on reboot, restart and confirm it disappears.
[How macOS removes extensions](https://developer.apple.com/documentation/systemextensions/installing-system-extensions-and-drivers)

## Terminal access

Use **Mitten → Install Command Line Tool…** or **Install Agent Skill…** to review optional user-level links. First use also offers **Install Both…**. Skipping leaves these options available in the Mitten menu. Mitten includes the CLI at `/Applications/Mitten.app/Contents/Resources/CLI/mitten` when installed in Applications. Run it with `--help` to check the installation. [Set up the command and try the offline sample](cli.md#use-the-installed-cli). The installer leaves PATH and shell startup files alone. If you added a path or link manually, update it when you move the app and remove it when you uninstall.

## Explore the welcome screen

From the checkout, run `make preview PREVIEW_ARGS=--first-use-preview` to open the
welcome screen using the Debug preview. In the installed app, **Help → Open
Parcel Sample** opens the sample tour and **Help → First Live Capture Guide**
opens the guide for live traffic.

## Recover a damaged CA record

If Mitten cannot read its saved CA record, stop capture and check account trust
in Keychain Access before moving the record. Use the SHA-256 fingerprint you
recorded when trusting Mitten, or calculate it from a known copy of that public
certificate. Compare it to the fingerprint on the certificate in Keychain Access.
Several certificates can share a name. If you cannot identify the exact CA,
keep the record and ask your administrator to help identify it.

For the identified certificate, remove its account trust and public item in
Keychain Access. If this Mac has a separate administrator trust setting, ask
the administrator to review it before changing any account deny rule.
Once you have verified that account trust is gone, quit Mitten. In Finder,
open `~/Library/Application Support/Mitten` and move only
`AccountCaptureCA.der` to the Trash. If it is a symbolic link, move the link
itself.

## Local connections and custom engines

Mitten sends localhost directly unless you [watch a port](development-mocks.md#watch-a-localhost-port)
or approve a development build. For those connections on macOS 26.5, a connection to a closed localhost TCP port may fail with
`ENETDOWN` (Network is down) while Mitten captures it, even when connecting
directly to the same port returns `ECONNREFUSED` (Connection refused). Clients
that retry only on `ECONNREFUSED` may skip the retry during capture.

A prepared replacement engine, such as one rebuilt with a modified LGPL library,
is selected only with the `MITTEN_MITMDUMP` environment variable when Mitten
opens. There is no menu command for choosing an engine; see
`Engine/Runtime/README.md`.

## Build and sign

This packaging path supports Apple Silicon. The app requires macOS 26 or later;
macOS refuses to launch it on earlier versions. The bundled engine module and
Network Extension still build for macOS 15, which is harmless because only the
app starts them. The Developer ID profiles belong to team `HD342US4ZN`.
Both allow the App Proxy provider as a system extension. Only the host
installs the extension.

| Component | Bundle ID | Provisioning profile file |
| --- | --- | --- |
| Mitten | `com.hedworth.Mitten` | `Host.provisionprofile` |
| Mitten Network Extension | `com.hedworth.Mitten.NetworkExtension` | `Extension.provisionprofile` |

Debug builds use `com.hedworth.Mitten.Debug`.

Quit Mitten and run `make install` to build, sign, notarize and install the current checkout
at `/Applications/Mitten.app`. The build needs Xcode, Rust 1.95 or later, OpenSSL 3 and a
Developer ID signing identity. With matching source, toolchain versions and provisioning profiles, it
reuses the verified, stapled app from `DerivedData/InstallCache`. A failed install can reuse
the same bundle on retry. A fresh build fetches the pinned mitmproxy_rs commit from GitHub. Set
`MITMPROXY_RS=/path/to/mitmproxy_rs` to use a local checkout.

After verifying the staged app, `make install` runs the bundled engine with
`--version` so macOS can validate its native libraries before the first capture.
This takes a few seconds on a fresh copy and uses a temporary home directory.
Finder copies and installs run as root skip this step, so the first capture may
take longer.

Store the two files above in `~/Library/Developer/Mitten/Profiles/`. The Makefile
looks there first, then in the installed app for each missing profile. It uses
the `Mitten` notarytool Keychain profile. Override `HOST_PROFILE`,
`EXTENSION_PROFILE` or `NOTARY_PROFILE` as needed. To install an existing
notarized bundle, run `make install INSTALL_APP=/path/to/Mitten.app`.

To build an archive separately for distribution, run these commands. Build and signing
outputs must be new directories.

```sh
python3 Scripts/build-single-app.py --upstream /path/to/mitmproxy_rs --output DerivedData/ReleaseBuild
python3 Scripts/sign-single-app.py DerivedData/ReleaseBuild/Mitten.app \
  --output DerivedData/SignedRelease \
  --host-profile /private/path/Host.provisionprofile \
  --extension-profile /private/path/Extension.provisionprofile
ditto DerivedData/SignedRelease/Mitten.xcarchive/Products/Applications/Mitten.app DerivedData/NotarizedRelease/Mitten.app
codesign --verify --deep --strict DerivedData/NotarizedRelease/Mitten.app
ditto -c -k --keepParent DerivedData/NotarizedRelease/Mitten.app DerivedData/Mitten-notary.zip
xcrun notarytool submit DerivedData/Mitten-notary.zip --keychain-profile Mitten --wait
xcrun stapler staple DerivedData/NotarizedRelease/Mitten.app
xcrun stapler validate DerivedData/NotarizedRelease/Mitten.app
codesign --verify --deep --strict DerivedData/NotarizedRelease/Mitten.app
spctl --assess --type execute --verbose=2 DerivedData/NotarizedRelease/Mitten.app
ditto -c -k --keepParent DerivedData/NotarizedRelease/Mitten.app DerivedData/Mitten.zip
shasum -a 256 DerivedData/Mitten.zip
```

To install the bundle produced above, run
`make install INSTALL_APP=DerivedData/NotarizedRelease/Mitten.app`.

Notarization uses an existing notarytool Keychain profile for the signing team. Keep
profiles, private keys, account credentials and generated release artifacts out
of the repository. The signing script verifies profile expiry, capabilities,
application IDs and a common installed Developer ID certificate before signing.
It verifies each CMS signature against Apple's roots from the system keychain
and requires the Mac provisioning signer extension before trusting its fields.
The exact verified bytes are embedded, avoiding a second read of the input file.
It signs the patched native module, reseals the runtime, then signs the extension
and host with their respective entitlements. It does not install anything.
Use notarytool for the assembled app. Xcode export re-signs nested runtime libraries without correctly resealing their containing bundle; the resulting submission fails notarization.
The signer checks the unsigned launcher's hash before copying the app. It
then updates the archive's `single-app.json` with the signed launcher's hash
before sealing the host. Record the final archive hash after notarization
for distribution checks.

## Integration contract

The base runtime remains the hash-pinned archive in `Engine/Runtime/runtime.lock.json`.
The native `mitmproxy_rs.abi3.so` module is rebuilt from commit
`029c0b30bcd4d27875eeaa6c08f54dc1c919fc01` with its Cargo lock. The extension uses
the same source plus `guarded-capture.patch`. `host-launcher.patch` removes the
standalone redirector installation and launches the enclosing Mitten executable
with `--mitten-extension` and the engine socket path. The host supplies its own
executable path through `MITTEN_HOST_EXECUTABLE`.

The second Mitten process has no inspector window. It validates the engine's
actual parent chain back to the signed Mitten UI (including process generations
and the running host's Developer ID requirement). It also requests a permit over
the active capture's UI-owned Unix socket. Kernel peer PIDs bind that permit to
the exact launched engine, session ID, rules path and a digest of the startup
routing policy. Stop revokes the permit and asks the engine to quiesce routing.
The provider checks the session, same-user process identity and installed policy
before claiming a new connection. The app shows a policy change as installed
after the engine acknowledges it.

The bundle includes the patches, Cargo and SwiftProtobuf locks, original license,
dependency notices and a `single-app.json` record with module hash, compiler,
architecture, engine deployment target and extension build. Increment the extension
build when its code changes.

Apple documents the required containing app, install location, matching identity,
signing and activation checks in [Installing System Extensions and Drivers](https://developer.apple.com/documentation/systemextensions/installing-system-extensions-and-drivers).

## Verification

Use a disposable Mac or VM. Assess the extracted app before placing it in
`/Applications`, then test without `MITTEN_MITMDUMP`. Record the engine process
path, extension version and signatures.
Send uniquely marked requests from controlled test apps to a controlled origin.
Verify HTTP rows and HTTPS tunnels with the expected app names. Check Pause,
Resume and **Capture System Processes**. Use **Hide System Traffic** to hide and
restore recorded service rows without changing the capture setting. Confirm fresh direct connections after
Stop and a forced engine exit. Test approval, cancellation and denial on a clean
Mac or VM. Keep Gatekeeper and normal extension security enabled.
