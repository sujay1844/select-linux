#!/bin/bash
# Build the guest in the revenant VM and copy the results to ./out. Steps: kernel userland pack
set -euo pipefail
cd "$(dirname "$0")"
vm() { colima ssh -p revenant -- "$@"; }
vm mkdir -p guest
tar cf - --exclude out --no-xattrs . | vm sh -c 'tar xf - -C ~/guest; cp ~/guest/kernel.config ~/'
for step in "${@:-pack}"; do vm bash -c "bash ~/guest/$step.sh > ~/$step.log 2>&1 || { tail -40 ~/$step.log; exit 1; }; tail -6 ~/$step.log"; done
mkdir -p out && vm tar cf - -C out . | tar xf - -C out
