//! Prints the driver's tool list as JSON on stdout: `{driverVersion, instructions, tools}`.
//! `scripts/snapshot-driver-tools.sh` turns it into the snapshot Rick bundles.

use cua_driver_sdk::abi::{
    cua_driver_buffer_free_v1, cua_driver_list_tools_json_v1, CuaDriverBuffer, CuaDriverStatus,
};
use cua_driver_sdk::rick_host::{self, RickHostOptions};
use cursor_overlay::CursorConfig;

fn main() {
    let state_dir = std::env::temp_dir().join(format!("rick-dump-tools-{}", std::process::id()));
    let mut handle = rick_host::start(RickHostOptions {
        host_bundle_id: "com.katipally.rick.dump-tools".into(),
        state_dir: state_dir.clone(),
        cursor: CursorConfig::default(),
    })
    .expect("start the driver runtime");
    let (mut tools, mut error) = (CuaDriverBuffer::empty(), CuaDriverBuffer::empty());
    let status = unsafe { cua_driver_list_tools_json_v1(&mut *handle, &mut tools, &mut error) };
    assert_eq!(status, CuaDriverStatus::Ok, "the tool list failed");
    let list: serde_json::Value =
        serde_json::from_slice(unsafe { std::slice::from_raw_parts(tools.data, tools.len) })
            .expect("tool list JSON");
    unsafe {
        cua_driver_buffer_free_v1(&mut tools);
        cua_driver_buffer_free_v1(&mut error);
    }
    let instructions = cua_driver_core::protocol::initialize_result()["instructions"].clone();
    println!(
        "{}",
        serde_json::json!({"driverVersion": env!("CARGO_PKG_VERSION"), "instructions": instructions, "tools": list["tools"]})
    );
    let _ = std::fs::remove_dir_all(state_dir);
    std::process::exit(0);
}
