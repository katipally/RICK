#!/bin/zsh
# Builds the embedded cua-driver. Inside an Xcode build it also copies the binary into the app's Resources.
set -euo pipefail
cd "${0:A:h:h}/Driver"
# A bare environment, so Xcode's variables never make cargo rebuild everything the next time it runs in a terminal.
env -i HOME="$HOME" PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" cargo build --release --locked -p cua-driver
if [[ -n ${TARGET_BUILD_DIR:-} && -n ${UNLOCALIZED_RESOURCES_FOLDER_PATH:-} ]]; then
  mkdir -p "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
  install -m 755 target/release/cua-driver "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/cua-driver"
fi
