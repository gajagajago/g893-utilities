#!/usr/bin/env bash
# Set one physical GPU (by index 0-7) to QPX/NPS4; see --help.
compute_mode=QPX
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/setup-partition-common.sh" "$@"
