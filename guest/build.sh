#!/bin/bash
# Build the guest on Ubuntu 24.04 and put the results in ./out. Elsewhere it runs in a colima VM (GUEST_VM names the profile).
# Steps, in order: packages sources kernel userland pack layout sqlite
set -euo pipefail
cd "$(dirname "$0")"
vm() { if [ "$(uname)" = Linux ]; then "$@"; else colima ssh -p "${GUEST_VM:-revenant}" -- "$@"; fi; }
# Fixed dates, so that everyone gets the same bytes. src/profile.tsv is only good for the exact build it was measured on.
fixed="TZ=UTC SOURCE_DATE_EPOCH=1798156800 KBUILD_BUILD_VERSION=1 KBUILD_BUILD_USER=select KBUILD_BUILD_HOST=linux KBUILD_BUILD_TIMESTAMP='2026-12-25 00:00:00 UTC'"
tar cf - --exclude out --no-xattrs . | vm bash -c 'mkdir -p ~/guest && tar xf - -C ~/guest'
for step in "${@:-pack}"; do vm bash -c "export $fixed; bash ~/guest/$step.sh > ~/$step.log 2>&1 || { tail -40 ~/$step.log; exit 1; }; echo \"== $step\"; tail -6 ~/$step.log"; done
mkdir -p out && vm bash -c 'mkdir -p ~/out && tar cf - -C ~/out .' | tar xf - -C out
