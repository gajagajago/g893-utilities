# Helpers shared by setup-partition-common.sh and unset-partition-common.sh.
# Sourced only; expects compute_mode (CPX or QPX) and index (0-7) to be set.
# Optional from the wrapper: label (script/run-folder name, default the compute
# mode) and mask_modes=1 (setup only: show the GPU's modes as N/A to non-root).
set -Eeuo pipefail
shopt -s nullglob
export LC_ALL=C

source_dir=/usr/src/amdgpu-7.2.3-2428518.24.04
validated_kernel=6.8.0-149-generic
kernel=$(uname -r)
run_dir=
stage=preflight
queued=0          # 1 while a memory-mode request is queued but not yet applied
cancel_mode=      # the active mode to write back to cancel that request

die() { echo "ERROR: $*" >&2; exit 1; }

case ${compute_mode:-} in
    CPX) parts_per_gpu=8 ;;
    QPX) parts_per_gpu=4 ;;
    *) echo 'Run one of the setup-*/unset-* wrappers, not this file.' >&2; exit 2 ;;
esac
label=${label:-${compute_mode,,}}
mask_modes=${mask_modes:-0}

# Physical GPUs in PCI-address order (the glob sorts under LC_ALL=C).
init_target() {
    local p
    physical=()
    for p in /sys/bus/pci/devices/*/current_memory_partition; do
        p=${p%/*}; physical+=("${p##*/}")
    done
    [[ ${#physical[@]} == 8 ]] || die "Expected eight physical GPUs with partition attributes, found ${#physical[@]}."
    target=${physical[$index]}
    sysfs=/sys/bus/pci/devices/$target
}

on_exit() {
    local rc=$?
    if (( rc != 0 )); then
        echo "Stopped during: $stage. Artifacts: ${run_dir:-not created}" >&2
        if (( queued )) && [[ -r $sysfs/current_memory_partition ]] &&
            [[ $(< "$sysfs/current_memory_partition") == "$cancel_mode" ]] &&
            [[ -r /sys/module/amdgpu/parameters/nps_test_bdf ]] &&
            [[ $(< /sys/module/amdgpu/parameters/nps_test_bdf) == "$target" ]]; then
            printf '%s\n' "$cancel_mode" > "$sysfs/current_memory_partition" &&
                echo "Cancelled the still-pending request on $target." >&2
        fi
        echo 'Do not force unload. See Recovery in README.md.' >&2
    fi
}

preflight_common() {
    local tool
    for tool in flock fuser make patch cp modinfo modprobe insmod dmesg grep tee awk; do
        command -v "$tool" >/dev/null || die "Missing command: $tool"
    done
    # One lock for every GPU index and action: each run reloads the whole hive.
    exec 9>/run/lock/gpu-partition-setup.lock
    flock -n 9 || die 'Another GPU partition setup or unset is running.'
    [[ $kernel == "$validated_kernel" ]] || die "Unvalidated kernel: $kernel; rebuild/ABI review required."
}

patched_loaded() { [[ -r /sys/module/amdgpu/parameters/nps_test_bdf ]]; }
mask_loaded() {
    [[ -r /sys/module/amdgpu/parameters/nps_test_mask_modes &&
       $(< /sys/module/amdgpu/parameters/nps_test_mask_modes) == Y ]]
}
# True if the loaded driver's mode masking is what this script wants.
mask_matches() {
    if (( mask_modes )); then mask_loaded; else ! mask_loaded; fi
}
configured_driver() {
    [[ -r /sys/module/amdgpu/parameters/nps_test_bdf &&
       -r /sys/module/amdgpu/parameters/nps_test_hive_reset ]] &&
    [[ $(< /sys/module/amdgpu/parameters/nps_test_bdf) == "$target" &&
       $(< /sys/module/amdgpu/parameters/nps_test_hive_reset) == Y ]]
}
check_modes() {
    local bdf compute memory
    for bdf in "${physical[@]}"; do
        [[ -r /sys/bus/pci/devices/$bdf/current_memory_partition ]] || die "$bdf lost its partition attributes."
        memory=$(< "/sys/bus/pci/devices/$bdf/current_memory_partition")
        compute=$(< "/sys/bus/pci/devices/$bdf/current_compute_partition")
        printf '%s: %s/%s\n' "$bdf" "$compute" "$memory"
        if [[ $bdf == "$target" ]]; then
            [[ $memory == NPS1 || $memory == NPS4 ]] || die "Unexpected memory mode on $target: $memory."
            [[ $compute == SPX || $compute == CPX || $compute == QPX ]] ||
                die "Unexpected compute mode on $target: $compute."
        else
            [[ $memory == NPS1 && $compute == SPX ]] ||
                die "Unexpected modes on $bdf; refusing changes. Roll back other GPUs first (see README.md)."
        fi
    done
}
# Logical GPUs that KFD exposes: total, and those on the target's PCI bus.
count_partitions() {
    local node domain location want_domain want_bus total=0 mine=0
    want_domain=$((16#${target%%:*}))
    want_bus=$((16#$(cut -d: -f2 <<< "$target")))
    for node in /sys/class/kfd/kfd/topology/nodes/*; do
        [[ $(< "$node/gpu_id") == 0 ]] && continue
        domain=$(awk '$1 == "domain" {print $2}' "$node/properties")
        location=$(awk '$1 == "location_id" {print $2}' "$node/properties")
        total=$((total + 1))
        (( domain == want_domain && (location >> 8) == want_bus )) && mine=$((mine + 1))
    done
    echo "$total $mine"
}
check_idle() {
    local devices=(/dev/kfd /dev/dri/card* /dev/dri/renderD*) rc
    [[ -e /dev/kfd ]] || die 'KFD is unavailable.'
    if fuser -v "${devices[@]}"; then
        die 'GPU device handles are open. Stop their workloads/containers/monitors first.'
    else
        rc=$?
        [[ $rc == 1 ]] || die "Device-use check failed ($rc)."
    fi
}
# Set the target's compute mode through the same driver handler amd-smi uses.
set_compute() {
    local mode=$1
    [[ $(< "$sysfs/current_compute_partition") == "$mode" ]] && return 0
    check_idle
    grep -qw "$mode" "$sysfs/available_compute_partition" ||
        die "$target does not offer $mode: $(< "$sysfs/available_compute_partition")"
    echo "Setting $target compute mode to $mode."
    printf '%s\n' "$mode" > "$sysfs/current_compute_partition"
    [[ $(< "$sysfs/current_compute_partition") == "$mode" ]] || die "$target did not enter $mode."
}
# Modules AMDGPU needs, by name, from the installed driver's dependency list.
read_deps() {
    local kind path
    deps=$(modprobe --show-depends amdgpu)
    # insmod does not read modprobe options. Require review rather than dropping them.
    if printf '%s\n' "$deps" | grep -E '^insmod .*/amdgpu\.ko[^ ]* +[^ ]' >/dev/null; then
        die 'AMDGPU has configured module options; incorporate them into load_patched before running.'
    fi
    dep_modules=()
    while read -r kind path _; do
        [[ $kind == insmod && ${path##*/} != amdgpu.ko* ]] || continue
        path=${path##*/}; dep_modules+=("${path%%.ko*}")
    done <<< "$deps"
    (( ${#dep_modules[@]} )) || die 'Could not read the AMDGPU dependency list.'
}
# Basic checks that a built module is the patched driver for this kernel.
check_module() {
    local m=$1
    [[ -f $m ]] || die "Missing module: $m"
    [[ $(modinfo -F vermagic "$m") == "$(modinfo -F vermagic amdgpu)" ]] || die "Module vermagic differs from stock: $m"
    [[ $(modinfo -F depends "$m") == "$(modinfo -F depends amdgpu)" ]] || die "Module dependencies differ from stock: $m"
    modinfo -F parm "$m" | grep -q '^nps_test_bdf:' || die "Missing target parameter: $m"
    modinfo -F parm "$m" | grep -q '^nps_test_hive_reset:' || die "Missing hive reset parameter: $m"
    if (( mask_modes )); then
        modinfo -F parm "$m" | grep -q '^nps_test_mask_modes:' || die "Missing mode-masking parameter: $m"
    fi
}
load_patched() {
    local extra=()
    if (( mask_modes )); then extra=(nps_test_mask_modes=1); fi
    modprobe -a "${dep_modules[@]}"
    insmod "$1" nps_test_bdf="$target" nps_test_hive_reset=1 "${extra[@]}"
    configured_driver || die 'Loaded driver parameters do not match.'
    mask_matches || die 'Loaded driver mode-masking setting does not match.'
}
# True if a kernel log file has an NPS-TEST line for the target with this text.
# Log prefixes differ by driver version ("BDF: amdgpu: ..." vs "amdgpu BDF: ...").
has_log() {
    grep -F "$target: " "$1" | grep -F "NPS-TEST: $2"
}
start_run_dir() {
    mkdir -p "${GPU_WORK_ROOT:-$base/runs}"
    run_dir=$(mktemp -d "${GPU_WORK_ROOT:-$base/runs}/$1-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
    exec > >(tee -a "$run_dir/setup.log") 2>&1
    echo "Log directory: $run_dir"
    dmesg --color=never > "$run_dir/before-kernel.log"
    check_modes > "$run_dir/before-modes.txt"
}
