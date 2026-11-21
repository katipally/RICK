#!/bin/zsh
# Builds librick_computer.a, the computer driver Rick links into itself, into build/rick-computer/<configuration>. Xcode runs it before every build; Debug gets the quick profile.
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
# Another Rust static library in the app (FluidAudio's) carries its own copy of Rust's std, and the linker refuses `rust_eh_personality` defined twice.
# Renaming it here, to a name of the same length, gives this copy its own; every reference to it sits in this archive.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
perl -0pe 's/_rust_eh_personality/_rick_eh_personality/g' target/$profile/librick_computer.a > "$work/librick_computer.a"
xcrun ranlib "$work/librick_computer.a"
# Replacing only a changed library keeps Xcode from relinking when nothing changed.
cmp -s "$work/librick_computer.a" "$out/librick_computer.a" || cp "$work/librick_computer.a" "$out/librick_computer.a"
