# Native headers

`rick_computer.h` is the C surface of `librick_computer.a`, the driver Rick links
into its own process. `../../scripts/build-driver.sh` refuses to build when it
differs from `Packages/RickKit/Sources/CRickComputer/include/rick_computer.h`.

`cua_driver_abi.h` is the versioned native ABI below it, generated from
`crates/cua-driver-sdk/src/abi.rs` by `cua-driver-bindgen`. It uses versioned
symbols, opaque handles, explicit buffer ownership, and callbacks for
asynchronous work. Every returned `CuaDriverBuffer` must be released with
`cua_driver_buffer_free_v1`.
