#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the Rust client for one of the OpenWRT ABIs used by LaLune.
#
# Usage: scripts/build-openwrt.sh <abi> [binary-name]
# Output: dist/openwrt/<abi>/<binary-name>
set -euo pipefail
export LC_ALL=C

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
abi=${1:?usage: scripts/build-openwrt.sh <abi> [binary-name]}
binary_name=${2:-client}
cache=${OPENWRT_BUILD_CACHE:-$root/.cache/openwrt-build}
mkdir -p "$cache"
cache=$(cd -- "$cache" && pwd)
work=$(mktemp -d "$cache/build.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

log() { printf '[openwrt-%s] %s\n' "$abi" "$*"; }
fail() { printf '[openwrt-%s][ERROR] %s\n' "$abi" "$*" >&2; exit 1; }

case "$abi" in
    aarch64) rust_target=aarch64-unknown-linux-musl; zig_target=aarch64-linux-musl; zig_flags=""; patch_atomics=0; build_std=0; elf_class=ELF64; elf_data="little endian"; elf_machine="AArch64" ;;
    x86_64) rust_target=x86_64-unknown-linux-musl; zig_target=x86_64-linux-musl; zig_flags=""; patch_atomics=0; build_std=0; elf_class=ELF64; elf_data="little endian"; elf_machine="X86-64" ;;
    i386) rust_target=i686-unknown-linux-musl; zig_target=x86-linux-musl; zig_flags="-mcpu=pentium4"; patch_atomics=0; build_std=0; elf_class=ELF32; elf_data="little endian"; elf_machine="Intel 80386" ;;
    armv7) rust_target=armv7-unknown-linux-musleabihf; zig_target=arm-linux-musleabihf; zig_flags="-mcpu=cortex_a9"; patch_atomics=0; build_std=0; elf_class=ELF32; elf_data="little endian"; elf_machine="ARM" ;;
    armv5) rust_target=armv5te-unknown-linux-musleabi; zig_target=arm-linux-musleabi; zig_flags="-mcpu=arm926ej_s"; patch_atomics=1; build_std=0; elf_class=ELF32; elf_data="little endian"; elf_machine="ARM" ;;
    mips) rust_target=mips-unknown-linux-musl; zig_target=mips-linux-musl; zig_flags="-mcpu=mips32r2 -msoft-float"; patch_atomics=1; build_std=1; elf_class=ELF32; elf_data="big endian"; elf_machine="MIPS" ;;
    mipsel_24kc) rust_target=mipsel-unknown-linux-musl; zig_target=mipsel-linux-musl; zig_flags="-mcpu=mips32r2 -msoft-float"; patch_atomics=1; build_std=1; elf_class=ELF32; elf_data="little endian"; elf_machine="MIPS" ;;
    *) fail "unknown ABI '$abi'" ;;
esac

for cmd in curl tar xz sha256sum cargo rustup readelf python3; do
    command -v "$cmd" >/dev/null 2>&1 || fail "missing command: $cmd"
done

zig_version=0.13.0
zig_archive="zig-linux-x86_64-$zig_version.tar.xz"
zig_sha256=d45312e61ebcc48032b77bc4cf7fd6915c11fa16e4aad116b66c9468211230ea
zig_dir="$cache/zig-linux-x86_64-$zig_version"
if [ ! -d "$zig_dir" ]; then
    if [ ! -f "$cache/$zig_archive" ]; then
        log "downloading $zig_archive"
        curl --fail --location --silent --show-error --retry 3 \
            --output "$work/zig.tar.xz" "https://ziglang.org/download/$zig_version/$zig_archive" ||
            curl --fail --location --silent --show-error --retry 3 \
                --output "$work/zig.tar.xz" "https://pkg.hexops.org/zig/$zig_archive?source=lalune-ci" ||
            fail "cannot download Zig $zig_version"
        printf '%s  %s\n' "$zig_sha256" "$work/zig.tar.xz" | sha256sum --check >&2
        mv "$work/zig.tar.xz" "$cache/$zig_archive"
    else
        printf '%s  %s\n' "$zig_sha256" "$cache/$zig_archive" | sha256sum --check >&2
    fi
    tar -xJf "$cache/$zig_archive" -C "$cache"
fi
export ZIG_GLOBAL_CACHE_DIR="$cache/zig-cache"
export ZIG_LOCAL_CACHE_DIR="$cache/zig-cache-local"

mkdir -p "$cache/bin"
for tool in cc c++; do
    name=zigcc
    [ "$tool" = "c++" ] && name=zigcxx
    cat > "$cache/bin/$name" <<EOF
#!/bin/sh
for a in "\$@"; do
    shift
    case "\$a" in
        --target=*|-target=*) ;;
        -melf_i386|-Wl,-melf_i386) ;;
        -mfix-cortex-a53-843419) ;;
        *) set -- "\$@" "\$a" ;;
    esac
done
exec "$zig_dir/zig" $tool -target $zig_target $zig_flags "\$@"
EOF
    chmod +x "$cache/bin/$name"
done
printf '#!/bin/sh\nexec "%s/zig" ar "$@"\n' "$zig_dir" > "$cache/bin/zigar"
chmod +x "$cache/bin/zigar"

upper=$(printf '%s' "$rust_target" | tr 'a-z-' 'A-Z_')
lower=$(printf '%s' "$rust_target" | tr '-' '_')
export "CARGO_TARGET_${upper}_LINKER=$cache/bin/zigcc"
export "CC_${lower}=$cache/bin/zigcc"
export "CXX_${lower}=$cache/bin/zigcxx"
export "AR_${lower}=$cache/bin/zigar"
export CARGO_PROFILE_RELEASE_STRIP=true
export CARGO_NET_RETRY=10
export CARGO_HTTP_TIMEOUT=600
export CARGO_HTTP_LOW_SPEED_LIMIT=0
export CARGO_HTTP_MULTIPLEXING=false
printf -v rustflags '%s\037' -C target-feature=+crt-static -C link-self-contained=no
export CARGO_ENCODED_RUSTFLAGS="${rustflags%$'\037'}"

rust_toolchain=nightly-2026-11-06
retry() {
    local attempts=$1 n=1
    shift
    until "$@"; do
        [ "$n" -lt "$attempts" ] || return 1
        log "retry $n/$attempts: $*"
        n=$((n + 1))
        sleep 5
    done
}
retry 5 rustup toolchain install "$rust_toolchain" --profile minimal --component rust-src
if [ "$build_std" = 0 ]; then
    retry 5 rustup target add --toolchain "$rust_toolchain" "$rust_target"
fi

cd "$root/rust-client"
if [ "$patch_atomics" = 1 ]; then
    python3 "$root/scripts/ramips-core-portability.py" .
fi
python3 "$root/scripts/musl-core-portability.py" . "$binary_name"

export CARGO_TARGET_DIR="$cache/target-$abi"
build_args=(+"$rust_toolchain" build --locked --release --target "$rust_target")
if [ "$build_std" = 1 ]; then
    build_args+=(-Z build-std=std,panic_abort)
fi
"cargo" "${build_args[@]}" --bin "$binary_name"

binary="$CARGO_TARGET_DIR/$rust_target/release/$binary_name"
[ -x "$binary" ] || fail "missing binary $binary"
header=$(readelf -h "$binary")
program_headers=$(readelf -l "$binary")
dynamic=$(readelf -d "$binary" 2>&1 || true)
if ! grep -q "Class:.*$elf_class" <<< "$header" ||
   ! grep -q "Data:.*$elf_data" <<< "$header" ||
   ! grep -q "Machine:.*$elf_machine" <<< "$header" ||
   grep -q 'INTERP' <<< "$program_headers" ||
   grep -q '(NEEDED)' <<< "$dynamic"; then
    printf 'Unexpected ELF ABI or linkage: %s\n%s\n%s\n%s\n' "$binary" "$header" "$program_headers" "$dynamic" >&2
    exit 1
fi
mkdir -p "$root/dist/openwrt/$abi"
install -m 755 "$binary" "$root/dist/openwrt/$abi/$binary_name"
sha256sum "$root/dist/openwrt/$abi/$binary_name"
