#!/usr/bin/env bash
# Return one physical GPU (by index 0-7) from masked QPX/NPS4 to SPX/NPS1; see --help.
compute_mode=QPX label=unk
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/unset-partition-common.sh" "$@"
