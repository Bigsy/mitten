# Develop Mitten

## Prerequisites

- An Apple Silicon Mac with macOS 26.6 or later and full Xcode 27. Complete Xcode's first-launch setup and check `xcodebuild -version` in your shell.
- Python 3.12 or later for the host tests, checked up to 3.15. The [schema checks](#build-and-test) need 3.12, which Homebrew's `python@3.12` provides as `python3.12`. The tests use the Python standard library and the macOS `openssl` and HTTP/2-capable `curl` tools.
- HTTPS access to `downloads.mitmproxy.org` for the first build. Xcode downloads the pinned arm64 runtime, checks its SHA-256 and verifies the extracted app's code signature before embedding it. See the [runtime notes](../Engine/Runtime/README.md).

## Build and test

From the root of a clean checkout, build Debug and check the embedded engine version.

```sh
make build XCODE_FLAGS='-jobs 2'
DerivedData/Build/Products/Debug/Mitten.app/Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump --version
```

Compare the mitmproxy version with [the runtime lock](../Engine/Runtime/runtime.lock.json). Run XCTest, host Python tests, bundled-engine tests and loopback wire fixtures together.

```sh
make test PYTHON=python3.12 XCODE_FLAGS='-jobs 2' NATIVE_TEST_JOBS=2 WIRE_TEST_JOBS=2
```

After changing substantial SwiftUI views, compile the Release configuration too. Its whole-module compiler can hit type-checking limits even when the Debug tests pass. This check builds the host app without installing it or activating the Network Extension.

```sh
xcodebuild -project Mitten.xcodeproj -scheme Mitten -configuration Release \
  -destination 'platform=macOS' -derivedDataPath "$PWD/DerivedData" \
  -jobs 3 CODE_SIGNING_ALLOWED=NO build
```

For performance investigations, run the [body storage benchmark](body-load.md) separately after the test suite finishes. It uses the bundled engine and local synthetic traffic. The regular suite checks the benchmark's calculations without timing the host. To compare two builds of the app under synthetic traffic, use the [traffic benchmark](performance.md).

The default host Python tests need only the standard library. Four structural schema checks skip when the optional Draft 2020-12 validator is absent. The seven ordinary CLI checks and the saved-command Codable test require `swiftc`. On macOS with Swift, the Python suite also compiles the provider's standalone policy tests using the local patches and shared identity vectors. CI installs the six wheel-only, SHA-256-pinned packages in [Tests/requirements-schema.txt](../Tests/requirements-schema.txt) into a fresh private venv and requires both dependencies before running the full unsigned suite with that venv's Python.

On macOS with Git and Swift installed, run the provider policy check against the checked-in patches and shared identity vectors. This works offline without building or installing the Network Extension.

```sh
python3 -B -m unittest discover -s Tests -p test_provider_policy.py -v
```

Run the optional schema checks from the repository root on macOS arm64 with Python 3.12.

```sh
umask 077
schema_scratch=$(mktemp -d "${TMPDIR:-/tmp}/mitten-schema.XXXXXX")
python3.12 -I -m venv "$schema_scratch/venv"
"$schema_scratch/venv/bin/python" -I -m pip --isolated --disable-pip-version-check install \
  --index-url https://pypi.org/simple --no-cache-dir --only-binary=:all: --require-hashes \
  -r Tests/requirements-schema.txt
"$schema_scratch/venv/bin/python" -B -m unittest discover -s Tests -p 'test_cli*schema.py' -v
rm -rf "$schema_scratch"
```

Installation downloads wheels. The schema tests use only local examples and compiled Codable probes. For an offline install, replace `--index-url https://pypi.org/simple` with `--no-index --find-links=/absolute/path/to/verified-wheels`. To run the full suite with validation, pass `PYTHON="$schema_scratch/venv/bin/python"` to the `make test` command above before removing the scratch directory.

When refreshing the optional validator, review its complete dependency set, obtain the Python 3.12 macOS arm64 wheels from PyPI, verify each wheel's SHA-256 against PyPI's file metadata, and update all exact versions and hashes together using canonical project names. Keep one approved wheel hash per package, with no source distributions or extras. Verify a fresh offline install with `--no-index --find-links`, `--only-binary=:all:` and `--require-hashes`, all ten schema tests with no skips, and rejection of a deliberately changed hash before updating the pins. Keep these packages optional locally. Do not add them to the app or bundled runtime.

Local Debug builds use Xcode's ad-hoc signing and require no developer account, signing certificate or provisioning profile. The offline Parcel fixture uses sample traffic and opens from the Debug build.

```sh
make preview XCODE_FLAGS='-jobs 2'
```

Live All Apps capture uses the system extension in a signed distribution build. See the [single-app guide](single-app-installation.md) for that workflow.
