# Rick computer-use driver

This directory is the Cargo workspace for the computer-use driver Rick links into
its own process. It is derived from Cua Driver (MIT, see `LICENSE.md` and
`../THIRD_PARTY_NOTICES.md`) and keeps only the macOS path.

## Crates

| Crate | Purpose |
| --- | --- |
| `rick-computer` | The static library Rick links (`librick_computer.a`), its C surface in `include/rick_computer.h`, and the `dump-tools` example |
| `cua-driver-sdk` | Runtime, authorization, sessions, and the C ABI `rick-computer` calls |
| `cua-driver-core` | Shared protocol, tool models, config, and CDP helpers |
| `cua-driver-contract` | Typed tool inputs and outputs |
| `platform-macos` | macOS AX, capture, input, browser, and cursor overlay host |
| `cursor-overlay` | Semantic cursor renderer and bounded compiled-theme loader |
| `cua-cursor-motion` | Cursor motion math |
| `cursor-theme-cli` | Builds and inspects cursor themes (`rick-cursor-theme`); see `crates/cursor-overlay/assets/README.md` |
| `cua-driver-bindgen` | Generates `include/cua_driver_abi.h` from `cua-driver-sdk` |

## Build

Xcode builds the library through `../scripts/build-driver.sh`. By hand:

```bash
MACOSX_DEPLOYMENT_TARGET=27.0 cargo build -p rick-computer --release
```

`rust-toolchain.toml` pins the toolchain and `rustfmt`; check formatting with
`cargo fmt --all -- --check`.

## Tool snapshot

The model sees the driver's tool schemas through
`../Packages/RickKit/Sources/RComputer/Resources/driver-tools.json`. After any
change to a tool's name, description, or input schema, regenerate it from this
library:

```bash
../scripts/snapshot-driver-tools.sh
```

## Tests

```bash
cargo test -p rick-computer -p cursor-overlay -p cua-driver-core -p cua-driver-sdk
```

`platform-macos` tests drive real apps and need an interactive desktop session.
