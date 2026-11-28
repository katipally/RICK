#!/bin/zsh
# Builds librick_computer.a, the computer driver Rick links into itself, into build/rick-computer/<configuration>. Xcode runs it when a driver source changed (the inputs list is written by xcodegen, see project.yml); Debug gets the quick profile.
set -euo pipefail
root=${0:A:h:h}
configuration=${CONFIGURATION:-Release}
header=Packages/RickKit/Sources/CRickComputer/include/rick_computer.h
cmp -s "$root/Driver/include/rick_computer.h" "$root/$header" || { print -u2 "error: $header differs from Driver/include/rick_computer.h. Copy the driver's header over it."; exit 1 }
profile=release
[[ $configuration == Debug ]] && profile=rick-dev
cd "$root/Driver"
# A bare environment, so Xcode's variables never make cargo rebuild everything the next time it runs in a terminal.
env -i HOME="$HOME" PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" MACOSX_DEPLOYMENT_TARGET=27.0 cargo build --locked -p rick-computer --profile $profile
out="$root/build/rick-computer/$configuration"
mkdir -p "$out"
# Another Rust static library in the app (FluidAudio's) carries its own copy of Rust's std, and the linker refuses `rust_eh_personality` and its siblings defined twice.
# Linking the Rust objects into one relocatable object that exports only the header's functions turns every other symbol of it local, so it cannot meet FluidAudio's copy.
# The Swift-built bridge objects stay separate members: ld asserts on Objective-C and Swift metadata that went through a relocatable link.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
grep -oE '\brick_computer_[a-z_]+\(' "$root/Driver/include/rick_computer.h" | tr -d '(' | sed 's/^/_/' | sort -u > "$work/exports.txt"
[[ -s $work/exports.txt ]] || { print -u2 "error: no rick_computer_* functions found in Driver/include/rick_computer.h."; exit 1 }
mkdir "$work/members"
(cd "$work/members" && ar x "$root/Driver/target/$profile/librick_computer.a")
rust=() bridges=()
for member in "$work"/members/*.o; do
  if otool -l "$member" | grep -q 'sectname __\(objc\|swift\)'; then bridges+=("$member"); else rust+=("$member"); fi
done
xcrun ld -r -arch arm64 -platform_version macos 27.0 27.0 -exported_symbols_list "$work/exports.txt" "${rust[@]}" -o "$work/rick_computer.o" || { print -u2 "error: could not link the driver's Rust objects into one object with only its public symbols."; exit 1 }
xcrun libtool -static -o "$work/librick_computer.a" "$work/rick_computer.o" "${bridges[@]}"
# Replacing only a changed library keeps Xcode from relinking when nothing changed.
cmp -s "$work/librick_computer.a" "$out/librick_computer.a" || cp "$work/librick_computer.a" "$out/librick_computer.a"
