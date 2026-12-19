# Contributing to Rick

Thanks for looking. Bug reports, fixes, docs and ideas are all welcome. By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

```
 issue (optional for small fixes) --> fork + branch --> build + test --> pull request
```

## Before you start

- Search the [issues](https://github.com/katipally/RICK/issues) first.
- For a bug, use the bug report form. For anything bigger than a small fix, open a feature request and talk it through before writing code, so nobody builds something that will not be merged.
- Security problems never go in a public issue. Follow [SECURITY.md](SECURITY.md).

## Build and test

Rick targets **macOS 27 and Xcode 27 or later**. You also need XcodeGen and a Rust toolchain. The exact steps are in [docs/getting-started.md](docs/getting-started.md); the scripts, tests and project layout are in [docs/development.md](docs/development.md).

```sh
./scripts/dev.sh                              # Debug build with live logs
swift test --package-path Packages/RickKit    # the package tests, no model assets or permissions needed
```

If you touch the Rust driver, also run `cargo fmt --all -- --check` from `Driver/`.

Signing options:

- An Apple Development or Developer ID certificate in your keychain keeps macOS privacy grants between rebuilds. `scripts/configure-signing.sh` picks one, or set `RICK_SIGNING_IDENTITY`.
- With no certificate, `RICK_ALLOW_ADHOC_SIGNING=1` is an explicit opt-in. Privacy grants then reset on every rebuild.
- Running a fork under your own Apple account means changing the bundle IDs and team ID. See [docs/forking.md](docs/forking.md). Do not include those changes in a pull request.

## Code style

There is no formatter config in the repo, so match what is around you.

- Swift uses 4 spaces, Rust uses 4 spaces and `rustfmt` (pinned by `Driver/rust-toolchain.toml`), shell uses 2 spaces. [.editorconfig](.editorconfig) has the rest.
- Keep changes small and on topic. Do not reformat code you are only passing by.
- Comments explain a non-obvious why, and doc comments say what a type or function is for. Do not restate the code.
- Run `xcodegen generate` after changing `project.yml`. `Rick.xcodeproj` is generated and ignored by git.
- A new `settings.json` key needs a row in `SettingsSchema`. A test fails without one.
- User-facing strings go in the String Catalogs (see "Translating Rick" in [docs/development.md](docs/development.md)). Model instructions, tool descriptions, log lines and CLI output stay in English.
- Do not commit `build/`, `dist/`, `.build-dev/`, `Driver/target/` or the local xcconfig files. They are in `.gitignore`.
- The driver in `Driver/` is a fork of [trycua/cua](https://github.com/trycua/cua) under the MIT license. Read [Driver/README.md](Driver/README.md) before changing it.

## Pull requests

1. Fork the repo and branch from `main`.
2. Make the change, add or update tests, and update the docs and README if behavior changed.
3. Run the tests above.
4. Open a pull request and fill in the template. Link the issue it closes.
5. Do not paste API keys, tokens or personal data into code, tests, logs or screenshots.

Contributions are licensed under the [Apache License 2.0](LICENSE), the same as the project (the `Driver/` folder stays MIT). Code you copy from elsewhere must be compatible with that, and must be listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
