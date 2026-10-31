#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
[[ -x Vendor/CUADriver/cua-driver ]] || { print -u2 'error: Prepare the background driver first: ./scripts/prepare-cua-driver.sh /path/to/cua-main'; exit 1; }
helpers="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/ComputerDriver"
mkdir -p "$helpers" "$resources"
ditto Vendor/CUADriver/cua-driver "$helpers/cua-driver"
for notice in LICENSE.md THIRD_PARTY_NOTICES.md source-lock.sha256; do ditto "Vendor/CUADriver/$notice" "$resources/$notice"; done
# Sign the helper first. Its final signed bytes are pinned in the outer app's sealed resources.
codesign --force --sign "${RICK_SIGNING_IDENTITY:-${EXPANDED_CODE_SIGN_IDENTITY:--}}" --options runtime "$helpers/cua-driver"
driver_hash=$(shasum -a 256 "$helpers/cua-driver" | cut -d ' ' -f 1)
print -r -- "{\"version\":\"0.38.0\",\"sha256\":\"$driver_hash\"}" > "$resources/manifest.json"
