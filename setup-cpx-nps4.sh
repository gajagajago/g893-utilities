#!/usr/bin/env bash
# Set the listed physical GPUs (comma-separated indexes 0-7) to CPX/NPS4; see --help.
compute_mode=CPX
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/setup-partition-common.sh" "$@"
