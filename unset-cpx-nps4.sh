#!/usr/bin/env bash
# Return one physical GPU (by index 0-7) from CPX/NPS4 to SPX/NPS1; see --help.
compute_mode=CPX
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/unset-partition-common.sh" "$@"
