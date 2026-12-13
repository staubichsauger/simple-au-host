#!/bin/bash
set -euo pipefail

# Keep the cached archive usable when switching between native and universal builds.
work="$PROJECT_TEMP_DIR/lame"
mkdir -p "$work"
cd "$work"
tar -xzf "$SRCROOT/Vendor/lame-4.1.tar.gz"
cat > config.h <<'CONFIG'
#define LAME_LIBRARY_BUILD 1
#define HAVE_STDINT_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_STRINGS_H 1
#define HAVE_LIMITS_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FENV_H 1
#define HAVE_UNISTD_H 1
#define HAVE_STRNLEN 1
#define STDC_HEADERS 1
#define TAKEHIRO_IEEE754_HACK 0
typedef float ieee754_float32_t;
typedef double ieee754_float64_t;
CONFIG
slices=()
for arch in arm64 x86_64; do
    clang -arch "$arch" -O3 -DNDEBUG -DHAVE_CONFIG_H -I. -Iinclude -Ilibmp3lame -c libmp3lame/*.c
    libtool -static -o "lame-$arch.a" ./*.o
    slices+=("lame-$arch.a")
done
lipo -create "${slices[@]}" -output libmp3lame.a
