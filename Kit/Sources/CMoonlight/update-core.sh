#!/bin/sh
# Refreshes core/ from moonlight-common-c at the commit below. Change the commit, run this, then run the tests.
# Two upstream files are left out: PlatformCrypto.c (AppleCrypto.c replaces it) and Pairing.c (Pairing.swift does).
set -eu
commit=b9260364ceec3cdf41cd617aab11a7a0bdbdbc6c
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git clone -q https://github.com/moonlight-stream/moonlight-common-c "$work/m"
git -C "$work/m" checkout -q "$commit"
git -C "$work/m" submodule update -q --init
rm -rf core
mkdir -p core/src core/enet core/nanors/deps/obl
cp "$work"/m/src/*.[ch] core/src/
rm core/src/PlatformCrypto.c core/src/Pairing.c
cp "$work/m/LICENSE.txt" core/
for f in callbacks compress host list packet peer protocol unix; do cp "$work/m/enet/$f.c" core/enet/; done
cp "$work/m/enet/LICENSE" core/enet/
cp -R "$work/m/enet/include" core/enet/
cp "$work"/m/nanors/rs.[ch] "$work/m/nanors/LICENSE" core/nanors/
cp "$work"/m/nanors/deps/obl/oblas_*.[ch] "$work"/m/nanors/deps/obl/gf2_8_*.h core/nanors/deps/obl/
