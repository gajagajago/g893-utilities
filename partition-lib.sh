# Helpers shared by setup-partition-common.sh and unset-partition-common.sh.
# Sourced only; expects compute_mode (CPX or QPX) and gpu_list (comma-separated
# physical GPU indexes 0-7, e.g. 0,1,2,3) to be set.
# Optional from the wrapper: label (script/run-folder name, default the compute
# mode) and mask_modes=1 (show the partitioned GPUs' modes as N/A to non-root).
set -Eeuo pipefail
shopt -s nullglob
export LC_ALL=C

source_dir=/usr/src/amdgpu-7.2.3-2428518.24.04
validated_kernel=6.8.0-149-generic
kernel=$(uname -r)
run_dir=
stage=preflight
queued=()         # GPUs with a memory-mode request queued but not yet applied
cancel_mode=      # the active mode to write back to cancel those requests
allow_unknown=0   # 1: listed GPUs may be half-initialized (compute mode UNKNOWN)
log_since=0       # kernel time (s) before the current requests; older log lines are ignored

die() { echo "ERROR: $*" >&2; exit 1; }

case ${compute_mode:-} in
    CPX) ;;
    QPX) ;;
    *) echo 'Run one of the setup-*/unset-* wrappers, not this file.' >&2; exit 2 ;;
esac
label=${label:-${compute_mode,,}}
mask_modes=${mask_modes:-0}

valid_gpu_list() { [[ $1 =~ ^[0-7](,[0-7])*$ ]]; }

# Physical GPUs in PCI-address order (the glob sorts under LC_ALL=C), and the
# chosen ones: targets (PCI addresses, sorted, no duplicates), target_list
# (the same joined by commas, as the driver option takes it), indexes, tag.
init_targets() {
    local p i
    local -A seen=()
    physical=()
    for p in /sys/bus/pci/devices/*/current_memory_partition; do
        p=${p%/*}; physical+=("${p##*/}")
    done
    [[ ${#physical[@]} == 8 ]] || die "Expected eight physical GPUs with partition attributes, found ${#physical[@]}."
    for i in ${gpu_list//,/ }; do seen[$i]=1; done
    indexes=() targets=()
    for i in 0 1 2 3 4 5 6 7; do
        [[ -n ${seen[$i]:-} ]] || continue
        indexes+=("$i"); targets+=("${physical[$i]}")
    done
    target_list=$(IFS=,; echo "${targets[*]}")
    tag=$(IFS=-; echo "${indexes[*]}")
}
sysfs_of() { echo "/sys/bus/pci/devices/$1"; }
memory_of() { cat "/sys/bus/pci/devices/$1/current_memory_partition"; }
compute_of() { cat "/sys/bus/pci/devices/$1/current_compute_partition"; }
in_list() {  # in_list BDF LIST...
    local x=$1 y; shift
    for y in "$@"; do [[ $x == "$y" ]] && return 0; done
    return 1
}
join_list() { local IFS=,; echo "$*"; }

on_exit() {
    local rc=$? bdf
    if (( rc != 0 )); then
        echo "Stopped during: $stage. Artifacts: ${run_dir:-not created}" >&2
        for bdf in "${queued[@]}"; do
            if [[ $(memory_of "$bdf" 2>/dev/null) == "$cancel_mode" ]] && loaded_list_has "$bdf"; then
                printf '%s\n' "$cancel_mode" > "$(sysfs_of "$bdf")/current_memory_partition" &&
                    echo "Cancelled the still-pending request on $bdf." >&2
            fi
        done
        echo 'Do not force unload. See Recovery in README.md.' >&2
    fi
}

preflight_common() {
    local tool
    for tool in flock fuser make patch cp modinfo modprobe insmod dmesg grep tee awk; do
        command -v "$tool" >/dev/null || die "Missing command: $tool"
    done
    # One lock for every GPU and action: each run reloads the whole hive.
    exec 9>/run/lock/gpu-partition-setup.lock
    flock -n 9 || die 'Another GPU partition setup or unset is running.'
    [[ $kernel == "$validated_kernel" ]] || die "Unvalidated kernel: $kernel; rebuild/ABI review required."
}

param() { cat "/sys/module/amdgpu/parameters/$1" 2>/dev/null; }
patched_loaded() { [[ -r /sys/module/amdgpu/parameters/nps_test_bdf ]]; }
mask_loaded() { [[ $(param nps_test_mask_modes) == Y ]]; }
# True if the loaded driver's mode masking is what this script wants.
mask_matches() {
    if (( mask_modes )); then mask_loaded; else ! mask_loaded; fi
}
# True if the patched driver is loaded with exactly this GPU list and the reset fix.
configured_driver() {  # configured_driver LIST
    [[ $(param nps_test_hive_reset) == Y && $(param nps_test_bdf) == "$1" ]]
}
# True if the loaded patched driver's GPU list includes this GPU.
loaded_list_has() {
    local list
    list=$(param nps_test_bdf) || return 1
    [[ ,$list, == *,$1,* ]]
}
# Partitioned GPUs (anything but SPX/NPS1) in PCI order, one per line.
partitioned_gpus() {
    local bdf
    for bdf in "${physical[@]}"; do
        [[ $(memory_of "$bdf") == NPS1 && $(compute_of "$bdf") == SPX ]] || echo "$bdf"
    done
}
show_modes() {
    local bdf
    for bdf in "${physical[@]}"; do
        printf '%s: %s/%s\n' "$bdf" "$(compute_of "$bdf")" "$(memory_of "$bdf")"
    done
}
# Print all modes. GPUs named as arguments may be partitioned (SPX/CPX/QPX,
# NPS1/NPS4); every other GPU must be SPX/NPS1.
check_modes() {  # check_modes ALLOWED...
    local bdf compute memory
    for bdf in "${physical[@]}"; do
        [[ -r /sys/bus/pci/devices/$bdf/current_memory_partition ]] || die "$bdf lost its partition attributes."
        memory=$(memory_of "$bdf")
        compute=$(compute_of "$bdf")
        printf '%s: %s/%s\n' "$bdf" "$compute" "$memory"
        if in_list "$bdf" "$@"; then
            [[ $memory == NPS1 || $memory == NPS4 ]] || die "Unexpected memory mode on $bdf: $memory."
            if [[ $compute == UNKNOWN ]] && (( allow_unknown )); then
                echo "  $bdf is half-initialized (compute mode UNKNOWN); the patched driver's reload should finish its pending change."
            else
                [[ $compute == SPX || $compute == CPX || $compute == QPX ]] ||
                    die "Unexpected compute mode on $bdf: $compute."
            fi
        else
            [[ $memory == NPS1 && $compute == SPX ]] ||
                die "$bdf is $compute/$memory but is not in the GPU list; include it in the list or unset it first."
        fi
    done
}
# Logical GPUs that KFD exposes on this GPU's PCI bus, or on all GPUs for "all".
count_partitions() {  # count_partitions BDF|all
    local node domain location want_domain= want_bus= n=0
    if [[ $1 != all ]]; then
        want_domain=$((16#${1%%:*}))
        want_bus=$((16#$(cut -d: -f2 <<< "$1")))
    fi
    for node in /sys/class/kfd/kfd/topology/nodes/*; do
        [[ $(< "$node/gpu_id") == 0 ]] && continue
        if [[ $1 != all ]]; then
            domain=$(awk '$1 == "domain" {print $2}' "$node/properties")
            location=$(awk '$1 == "location_id" {print $2}' "$node/properties")
            (( domain == want_domain && (location >> 8) == want_bus )) || continue
        fi
        n=$((n + 1))
    done
    echo "$n"
}
# Partitions each compute mode gives one physical MI300X (8 XCDs).
parts_of() {
    case $1 in SPX) echo 1 ;; DPX) echo 2 ;; QPX) echo 4 ;; CPX) echo 8 ;; *) echo 0 ;; esac
}
# Each GPU must show the partition count of its compute mode; so must the total.
check_counts() {
    local bdf want n total=0
    for bdf in "${physical[@]}"; do
        want=$(parts_of "$(compute_of "$bdf")")
        n=$(count_partitions "$bdf")
        [[ $n == "$want" ]] || die "Expected $want logical GPUs on $bdf, found $n."
        total=$((total + want))
    done
    n=$(count_partitions all)
    [[ $n == "$total" ]] || die "Expected $total logical GPUs in total, found $n."
    echo "Logical GPUs: $total total"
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
# Set a GPU's compute mode through the same driver handler amd-smi uses.
set_compute() {  # set_compute BDF MODE
    local bdf=$1 mode=$2 sysfs
    sysfs=$(sysfs_of "$bdf")
    [[ $(compute_of "$bdf") == "$mode" ]] && return 0
    check_idle
    grep -qw "$mode" "$sysfs/available_compute_partition" ||
        die "$bdf does not offer $mode: $(< "$sysfs/available_compute_partition")"
    echo "Setting $bdf compute mode to $mode."
    printf '%s\n' "$mode" > "$sysfs/current_compute_partition"
    [[ $(compute_of "$bdf") == "$mode" ]] || die "$bdf did not enter $mode."
}
# Queue a memory-mode request on each GPU; firmware gets them at driver removal.
# Direct sysfs write uses the same driver handler as AMD SMI, without its prompt.
queue_memory() {  # queue_memory MODE CANCEL_MODE BDF...
    local mode=$1 bdf; cancel_mode=$2; shift 2
    check_idle
    log_since=$(awk '{print $1 - 2}' /proc/uptime)  # margin for clock differences
    for bdf in "$@"; do
        queued+=("$bdf")
        printf '%s\n' "$mode" > "$(sysfs_of "$bdf")/current_memory_partition"
    done
    dmesg --color=never > "$run_dir/queued-kernel.log"
    for bdf in "$@"; do
        has_log "$bdf" "$run_dir/queued-kernel.log" "queued per-device mode=${mode#NPS}" ||
            die "Missing queue log for $bdf."
    done
}
# Unload the driver, which sends the queued requests to firmware.
send_requests() {
    modprobe -r amdgpu
    queued=()
    dmesg --color=never > "$run_dir/request-kernel.log"
}
# After the reload: each GPU is in MODE and firmware reported success.
check_requests() {  # check_requests MODE BDF...
    local mode=$1 bdf; shift
    for bdf in "$@"; do
        [[ $(memory_of "$bdf") == "$mode" ]] || die "$bdf did not enter $mode."
        has_log "$bdf" "$run_dir/request-kernel.log" "firmware request $mode returned 0" ||
            die "Missing firmware success log for $bdf."
    done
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
# True if a built module takes a GPU list (v3 patch), not just one GPU (v2).
module_takes_list() { modinfo -F parm "$1" 2>/dev/null | grep -q '^nps_test_bdf:.*comma-separated'; }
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
load_patched() {  # load_patched MODULE LIST
    local extra=()
    if (( mask_modes )); then extra=(nps_test_mask_modes=1); fi
    [[ $2 != *,* ]] || module_takes_list "$1" || die "Module takes only one GPU (old v2 build): $1"
    modprobe -a "${dep_modules[@]}"
    insmod "$1" nps_test_bdf="$2" nps_test_hive_reset=1 "${extra[@]}"
    configured_driver "$2" || die 'Loaded driver parameters do not match.'
    mask_matches || die 'Loaded driver mode-masking setting does not match.'
}
# True if a kernel log file has an NPS-TEST line for this GPU with this text,
# written after log_since (the saved logs hold earlier runs' lines too).
# Log prefixes differ by driver version ("BDF: amdgpu: ..." vs "amdgpu BDF: ...").
has_log() {  # has_log BDF FILE TEXT
    awk -F'[][]' -v t="$log_since" '$2 + 0 > t' "$2" | grep -F "$1: " | grep -F "NPS-TEST: $3"
}
start_run_dir() {
    mkdir -p "${GPU_WORK_ROOT:-$base/runs}"
    run_dir=$(mktemp -d "${GPU_WORK_ROOT:-$base/runs}/$1-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
    exec > >(tee -a "$run_dir/setup.log") 2>&1
    echo "Log directory: $run_dir"
    dmesg --color=never > "$run_dir/before-kernel.log"
    show_modes > "$run_dir/before-modes.txt"
}
