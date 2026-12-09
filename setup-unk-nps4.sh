#!/usr/bin/env bash
# Set the listed physical GPUs (comma-separated indexes 0-7) to QPX/NPS4, shown as N/A to non-root amd-smi/rocm-smi; see --help.
compute_mode=QPX label=unk mask_modes=1
source "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/setup-partition-common.sh" "$@"
