#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
source_dir=${1:?Usage: ./scripts/prepare-cua-driver.sh /path/to/cua-main}
cargo build --locked --release --manifest-path "$source_dir/libs/cua-driver/rust/Cargo.toml" \
  --target-dir "$PWD/build/cua-driver" -p cua-driver
[[ $(build/cua-driver/release/cua-driver --version) == 'cua-driver 0.38.0' ]] || { print -u2 'Expected reviewed CUA driver 0.38.0'; exit 1; }
mkdir -p Vendor/CUADriver
ditto build/cua-driver/release/cua-driver Vendor/CUADriver/cua-driver
ditto "$source_dir/LICENSE.md" Vendor/CUADriver/LICENSE.md
ditto "$source_dir/libs/cua-driver/rust/THIRD_PARTY_NOTICES.md" Vendor/CUADriver/THIRD_PARTY_NOTICES.md
shasum -a 256 "$source_dir/libs/cua-driver/rust/Cargo.lock" | cut -d ' ' -f 1 > Vendor/CUADriver/source-lock.sha256
print 'Prepared CUA driver 0.38.0. Build Rick to embed and sign it.'
