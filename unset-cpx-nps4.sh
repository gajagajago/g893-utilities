#!/usr/bin/env bash
# Return the listed physical GPUs (comma-separated indexes 0-7) from CPX/NPS4 to SPX/NPS1; see --help.
compute_mode=CPX
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/unset-partition-common.sh" "$@"
