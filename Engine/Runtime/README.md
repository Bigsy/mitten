# Bundled capture runtime

Xcode embeds the upstream macOS application for Apple silicon at
`Mitten.app/Contents/Helpers/mitmproxy.app`. `runtime.lock.json` pins the download
URL and SHA-256. Builds verify the complete archive on every use, preserve its
frameworks, internal symlinks and upstream signatures, and fail on unsupported
architectures or corrupt input. The first build downloads about 53 MB. Subsequent
builds use `PROJECT_TEMP_DIR/CaptureRuntime`. Delete a damaged cache entry before
retrying. Both Debug and Release builds run the same packaging phase before
Xcode signs Mitten. The script needs network access on the first build, so the
app target's Xcode script sandbox is disabled.

The release is mitmdump 12.3.2, Python 3.15.2 and mitmproxy_rs 0.12.16. The exact
mitmproxy and mitmproxy_rs source commits are recorded in the lock. The upstream
mitmproxy commit's `uv.lock` specifies mitmproxy_rs 0.12.16. The frozen binary omits
that wheel's distribution metadata, so the pin identifies it through the upstream
release archive and source lock. The checksum records the archive fetched from
the upstream HTTPS release endpoint.

The whole upstream app is retained, including its unused console/web entry
points and stock redirector resources. Mitten continues to launch local capture
with `MITMPROXY_KEEP_REDIRECTOR=1`. The single-app release assembly replaces the
native launcher module and embeds its guarded extension in the Mitten host.
The embedded stock redirector resources are unused and do not replace it.
There is no installation or extension approval action in the packaging script.

`THIRD-PARTY-NOTICES.txt` and its source inventory are copied into
`Mitten.app/Contents/Resources/CaptureRuntime`. They contain upstream license,
copyright and notice texts for Python packages, native libraries, vendored code
and Rust crates, including Rust standard-library notices, the retained mitmweb npm
dependencies, and SwiftProtobuf. The inventory conservatively includes build and
other-platform dependencies from the upstream locks. BoringTun 0.7.1 is pinned by
the provider's Cargo.lock. For packages that omit license files, the inventory
includes package declarations and available repository notices. Repeated
texts are deduplicated by SHA-256 after normalizing trailing whitespace and
indenting heading rules that Git would mistake for conflict markers. The original notices inside the upstream app
also remain intact. Source URLs identify corresponding source, including
MPL-covered certifi and publicsuffix2 data. The native library inventory includes
OpenSSL 4.0.3 in cryptography, OpenSSL 4.1.1 in the bundled dylibs, liblzma 5.8.5,
libzstd 1.6.0 and libmpdec 4.0.1.

To regenerate the checked-in notices, using only integrity-checked source inputs:

```sh
python3 Scripts/runtime-notices.py /private/tmp/mitten-notice-sources
```

The packaging pin identifies the upstream executable archive. A pin update must review source versions, archive
integrity, notices, architecture support and capture compatibility together.

## Rebuilding with a modified LGPL library

The bundled engine uses **ldap3 2.9.1**, Copyright 2013–2020 Giovanni Cannata,
under LGPL-3.0-or-later. Its pinned source archive and the full LGPL/GPL texts are
in the notice inventory. Mitten does not restrict replacement of the engine for
debugging modifications to that library.

Obtain the mitmproxy source commit in `runtime.lock.json` and the ldap3 source
archive identified in `notice-sources.json`. In a macOS development checkout,
install the upstream locked environment (`uv sync --frozen --python 3.15.2`),
activate it with `source .venv/bin/activate`, then install your modified ldap3
into that environment. Keep that environment active and do not run a resync that
would replace your modified library. The upstream freezing
recipe is `release/specs/onedir.spec`, invoked by `python release/build.py macos-app`.
For a local unsigned rebuild, change that spec's `codesign_identity` from
`Developer ID Application` to `None` before freezing. The upstream source lock
and build scripts supply the dependencies and recipe required to rebuild the
combined engine. The resulting executable is
`release/build/pyinstaller/out/mitmproxy.app/Contents/MacOS/mitmdump` (see the
upstream build script for its output directory).

Before using it, install the matching host-launcher module from your signed
Mitten app into this separate rebuilt engine. From the Mitten source checkout:

```sh
python3 Scripts/prepare-replacement-engine.py /path/to/rebuilt/mitmproxy.app --host-app /Applications/Mitten.app
```

The same preparation script is distributed at
`Mitten.app/Contents/Resources/CaptureRuntime/prepare-replacement-engine.py`.

This copies only the patched mitmproxy_rs module, ad-hoc signs the local rebuilt
engine and records the module hash. Your modified ldap3 remains in the rebuilt
Python archive.

To capture with the rebuilt engine, quit Mitten, then open it with the
`MITTEN_MITMDUMP` environment variable set to the engine's
`Contents/MacOS/mitmdump`. The preparation script prints this command for your
paths:

```sh
open --env MITTEN_MITMDUMP=/path/to/rebuilt/mitmproxy.app/Contents/MacOS/mitmdump /Applications/Mitten.app
```

Then choose **Capture → Start Capture**. Mitten reads the variable when it opens, so quit
it first: `open` only brings a running Mitten forward. Mitten uses that engine
for capture, and for certificate setup when it has to create the capture CA,
until it quits. The path must be absolute and name `mitmdump`, not a sibling
entry point such as `mitmweb`. Mitten checks the engine before running it, at
each capture start and whenever certificate setup creates the CA. It rejects an
unprepared external engine and reports the problem instead of falling back to the
bundled engine. To return to the bundled engine, quit Mitten and open it without the
variable. Mitten has no menu command for choosing an engine and keeps no saved
engine choice. From a Mitten source checkout, `make run MITTEN_MITMDUMP=…` passes the same variable.

The signed Mitten host in `/Applications` still performs normal extension
approval and authorizes each capture through a permit for that session and its
direct child engine. Starting an engine from an unrelated shell does not grant
access to Mitten's entitled helper.
