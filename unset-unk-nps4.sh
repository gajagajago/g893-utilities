#!/usr/bin/env bash
# Return the listed physical GPUs (comma-separated indexes 0-7) from masked QPX/NPS4 to SPX/NPS1; see --help.
compute_mode=QPX label=unk
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/unset-partition-common.sh" "$@"
