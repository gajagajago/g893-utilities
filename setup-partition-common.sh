# Shared body of setup-cpx-nps4.sh and setup-qpx-nps4.sh. Do not run directly.
# The wrapper sets compute_mode (CPX or QPX) and sources this file with "$@".
# Run during a maintenance window with all GPUs idle and console recovery ready.
# Builds a fresh patched AMDGPU module and changes only one physical GPU to
# <compute_mode>/NPS4. No workload tests.
base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$(basename -- "$0")
index=${1:-}
source "$base/partition-lib.sh"

mask_note=
if (( mask_modes )); then
    mask_note="
Also applies mask-dkms.patch and loads the driver with nps_test_mask_modes=1:
amd-smi and rocm-smi run without root show this GPU's modes as N/A. Root
(sudo) still sees $compute_mode/NPS4, and the kernel log records the masking
at every load."
fi

if [[ $index == --help || $index == -h ]]; then
    cat <<HELP
Usage: sudo bash $script GPU_INDEX

GPU_INDEX is the physical GPU's position (0-7) in PCI-address order, which is
the amd-smi index while every GPU is in SPX mode:
  0=0000:06:00.0 1=0000:16:00.0 2=0000:66:00.0 3=0000:76:00.0
  4=0000:86:00.0 5=0000:96:00.0 6=0000:e6:00.0 7=0000:f6:00.0

Applies v2-dkms.patch to a fresh source copy, builds and temporarily loads
AMDGPU, then sets the chosen physical GPU to $compute_mode/NPS4
($parts_per_gpu logical GPUs). The other seven GPUs must be SPX/NPS1.$mask_note
All eight GPUs must be idle. Have independent SSH and console/power recovery
available. Driver reload affects the entire GPU hive. No workload tests run.
If the patched driver for this GPU is already loaded and the GPU is in NPS4,
only the compute mode is changed (no reload). Undo with unset-$label-nps4.sh.

Optional environment variables (pass using sudo env NAME=value ...):
  GPU_WORK_ROOT  Persistent build/log directory (default: <script-dir>/runs)
  GPU_JOBS       Build parallelism (default: 8)

Build target kernel: $validated_kernel
Source: $source_dir
The installed driver and boot configuration are not replaced.
HELP
    exit 0
fi
[[ $# == 1 && $index =~ ^[0-7]$ ]] || { echo "Usage: sudo bash $script GPU_INDEX (0-7); see --help." >&2; exit 2; }
[[ $EUID == 0 ]] || { echo "Run with sudo bash $script $index." >&2; exit 1; }

patch_file=$base/v2-dkms.patch
mask_patch=$base/mask-dkms.patch
jobs=${GPU_JOBS:-8}
init_target
echo "GPU $index = $target; goal $compute_mode/NPS4"
trap on_exit EXIT
preflight_common
[[ $jobs =~ ^[1-9][0-9]*$ ]] || die 'GPU_JOBS must be a positive integer.'

check_final() {
    local total mine
    check_modes
    [[ $(< "$sysfs/current_compute_partition") == "$compute_mode" &&
       $(< "$sysfs/current_memory_partition") == NPS4 ]] || die "$target did not enter $compute_mode/NPS4."
    read -r total mine < <(count_partitions)
    echo "Logical GPUs: $total total, $mine on $target"
    [[ $mine == "$parts_per_gpu" ]] || die "Expected $parts_per_gpu logical GPUs on $target, found $mine."
    [[ $total == $((7 + parts_per_gpu)) ]] || die "Expected $((7 + parts_per_gpu)) logical GPUs in total, found $total."
}
# Ask the driver's compute-mode table whether a mode allows NPS4. This only
# changes what the query files report; it does not touch the hardware.
mode_allows_nps4() {
    local cfg=$sysfs/compute_partition_config ok=0 saved
    [[ -w $cfg/xcp_config && -r $cfg/supported_nps_configs ]] || return 0
    saved=$(< "$cfg/xcp_config")
    printf '%s\n' "$1" > "$cfg/xcp_config"
    grep -qw NPS4 "$cfg/supported_nps_configs" && ok=1
    printf '%s\n' "$saved" > "$cfg/xcp_config"
    (( ok ))
}

check_modes
# Without a reload only if the loaded patched driver also has the wanted masking.
if configured_driver && mask_matches && [[ $(< "$sysfs/current_memory_partition") == NPS4 ]]; then
    if [[ $(< "$sysfs/current_compute_partition") == "$compute_mode" ]]; then
        check_final
        echo "$target is already $compute_mode/NPS4 under v2; no reload needed."
        exit 0
    fi
    stage=compute-only
    set_compute "$compute_mode"
    check_final
    echo "Done: $target $compute_mode/NPS4 (compute mode changed only, no reload)."
    exit 0
fi
check_idle
mode_allows_nps4 "$compute_mode" || die "The driver does not allow $compute_mode with NPS4."
[[ -f $patch_file && -d $source_dir ]] || die 'Missing v2 patch or pristine DKMS source.'
(( ! mask_modes )) || [[ -f $mask_patch ]] || die 'Missing mode-masking patch.'
[[ -d /lib/modules/$kernel/build ]] || die 'Missing kernel build headers.'
if [[ -r /sys/kernel/security/lockdown ]]; then
    grep -q '\[none\]' /sys/kernel/security/lockdown || die 'Kernel lockdown blocks this unsigned module.'
fi
read_deps

start_run_dir "gpu$index-$label-nps4"
cp -a "$(modinfo -n amdgpu)" "$run_dir/"
printf '%s\n' "$deps" > "$run_dir/stock-dependencies.txt"
echo "Dependencies to preload: ${dep_modules[*]}"

stage=build
cp -a "$source_dir" "$run_dir/source"
patch --dry-run -p1 -d "$run_dir/source" -i "$patch_file"
patch -p1 -d "$run_dir/source" -i "$patch_file"
if (( mask_modes )); then
    patch -p1 -d "$run_dir/source" -i "$mask_patch"
fi
echo 'Building AMDGPU; see build.log for progress.'
make -C "$run_dir/source" KERNELVER="$kernel" num_cpu_cores="$jobs" > "$run_dir/build.log" 2>&1
module=$run_dir/source/amd/amdgpu/amdgpu.ko
check_module "$module"

stage=initial-reload
check_idle
modprobe -r amdgpu
load_patched "$module"
check_modes

if [[ $(< "$sysfs/current_memory_partition") != NPS4 ]]; then
    # Enter the goal compute mode while still NPS1 (both CPX and QPX allow NPS1),
    # so the GPU never holds a compute mode that NPS4 does not allow.
    stage=compute-before-nps4
    set_compute "$compute_mode"
    stage=nps4-request
    check_idle
    # Direct sysfs write uses the same driver handler as AMD SMI, without its prompt.
    queued=1 cancel_mode=NPS1
    printf 'NPS4\n' > "$sysfs/current_memory_partition"
    dmesg --color=never > "$run_dir/queued-kernel.log"
    has_log "$run_dir/queued-kernel.log" "queued per-device mode=4" || die 'Missing target queue log.'
    stage=nps4-reload
    modprobe -r amdgpu
    queued=0
    dmesg --color=never > "$run_dir/request-kernel.log"
    # Reload the patched driver even if firmware rejected the request, so the host can initialize.
    load_patched "$module"
    check_modes
    [[ $(< "$sysfs/current_memory_partition") == NPS4 ]] || die "$target did not enter NPS4."
    has_log "$run_dir/request-kernel.log" "firmware request NPS4 returned 0" || die 'Missing firmware success log.'
fi

stage=compute
set_compute "$compute_mode"
check_final
check_final > "$run_dir/final-modes.txt"
dmesg --color=never > "$run_dir/final-kernel.log"
stage=complete
echo "Done: $target $compute_mode/NPS4; other seven GPUs SPX/NPS1. No workload tests run."
if (( mask_modes )); then echo "Non-root amd-smi/rocm-smi show $target's modes as N/A."; fi
echo "Module: $module"
echo 'This driver is loaded temporarily; automatic boot loading is not configured.'
