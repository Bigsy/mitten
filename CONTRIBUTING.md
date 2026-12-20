# Contributing to Mitten

Start with the [development guide](docs/development.md) to build and test a checkout on Apple Silicon and open the offline Parcel preview. The [architecture guide](docs/architecture.md) traces capture, storage, replay and CLI access to the code. Changes that need the live Network Extension belong on the [signed build and installation path](docs/single-app-installation.md).

## Scope a change

- For a bug, describe what you expected, what happened, and how to reproduce it with the sample or a synthetic fixture. Include the Mitten revision or version and the macOS version.
- For a feature, describe the debugging workflow it would improve and where the current workflow falls short.
- In a pull request, explain the behavior change and include the checks you ran and their results. Keep unrelated refactors out of the change. Follow the [replay contract](docs/edit-and-resend.md#replay-contract) for Edit & Resend and Copy as cURL.

Use synthetic traffic in issues, pull requests and tests. Review screenshots and logs for private data before sharing. Send potential vulnerabilities through the [security reporting process](SECURITY.md).

Keep reusable synthetic inputs in `Fixtures/` or `Tests/`. Save local screenshots, run logs and test reports in the ignored `Verification/` directory. Git also ignores new `.har` and `.mitten` exports by default.

## Choose checks for your change

`make test` runs the Xcode, host Python, bundled-engine and loopback wire suites. Use the [development guide](docs/development.md) for prerequisites and commands.

- **Inspector UI.** Use the offline Parcel preview in compact and wide layouts, in light and dark mode. For changes to updates, selection or retention, try the busy fixture with `make preview PREVIEW_ARGS="--busy-fixture"`.
- **Capture, rules and the engine bridge.** Exercise the Swift and Python sides when changing wire data, policy or shared limits. The [tests](Tests/) include protocol vectors and controlled wire fixtures.
- **Routing, extension approval or certificate trust.** Use a controlled origin on a disposable Mac or VM and record a unique request marker with your results. A preview or local test suite cannot establish that the installed extension or macOS approval works. [Live verification guide](docs/single-app-installation.md#verification)
