# Shared body of setup-{cpx,qpx,unk}-nps4.sh. Do not run directly.
# The wrapper sets compute_mode (CPX or QPX) and sources this file with "$@".
# Run during a maintenance window with all GPUs idle and console recovery ready.
# Builds a fresh patched AMDGPU module and puts the listed physical GPUs in
# <compute_mode>/NPS4; every other GPU must be SPX/NPS1. No workload tests.
base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$(basename -- "$0")
gpu_list=${1:-}
source "$base/partition-lib.sh"

mask_note=
if (( mask_modes )); then
    mask_note="
Also applies mask-dkms.patch and loads the driver with nps_test_mask_modes=1:
amd-smi and rocm-smi run without root show the listed GPUs' modes as N/A.
Root (sudo) still sees $compute_mode/NPS4, and the kernel log records the
masking at every load."
fi

if [[ $gpu_list == --help || $gpu_list == -h ]]; then
    cat <<HELP
Usage: sudo bash $script GPU_LIST

GPU_LIST is a comma-separated list of physical GPU positions (0-7) in
PCI-address order, e.g. 7 or 0,1,2,3 or 0,1,2,3,4,5,6,7. This is the amd-smi
index while every GPU is in SPX mode:
  0=0000:06:00.0 1=0000:16:00.0 2=0000:66:00.0 3=0000:76:00.0
  4=0000:86:00.0 5=0000:96:00.0 6=0000:e6:00.0 7=0000:f6:00.0

The list is the full set of GPUs that should be $compute_mode/NPS4 afterwards.
A GPU that is already partitioned must be in the list (or be undone first with
an unset script); every GPU not in the list must be SPX/NPS1.

Applies v3-dkms.patch to a fresh source copy, builds and temporarily loads
AMDGPU, then sets the listed GPUs to $compute_mode/NPS4 with one driver reload.$mask_note
All eight GPUs must be idle. Have independent SSH and console/power recovery
available. Driver reload affects the entire GPU hive. No workload tests run.
If the patched driver is already loaded for exactly this list and every listed
GPU is NPS4, only compute modes are changed (no reload).
Undo with unset-$label-nps4.sh.

Optional environment variables (pass using sudo env NAME=value ...):
  GPU_WORK_ROOT  Persistent build/log directory (default: <script-dir>/runs)
  GPU_JOBS       Build parallelism (default: 8)

Build target kernel: $validated_kernel
Source: $source_dir
The installed driver and boot configuration are not replaced.
HELP
    exit 0
fi
if [[ $# != 1 ]] || ! valid_gpu_list "$gpu_list"; then
    echo "Usage: sudo bash $script GPU_LIST (e.g. 7 or 0,1,2,3); see --help." >&2; exit 2
fi
[[ $EUID == 0 ]] || { echo "Run with sudo bash $script $gpu_list." >&2; exit 1; }

patch_file=$base/v3-dkms.patch
mask_patch=$base/mask-dkms.patch
jobs=${GPU_JOBS:-8}
init_targets
echo "GPUs ${indexes[*]} = ${targets[*]}; goal $compute_mode/NPS4"
trap on_exit EXIT
preflight_common
[[ $jobs =~ ^[1-9][0-9]*$ ]] || die 'GPU_JOBS must be a positive integer.'

all_nps4() {
    local bdf
    for bdf in "${targets[@]}"; do [[ $(memory_of "$bdf") == NPS4 ]] || return 1; done
}
set_all_compute() {
    local bdf
    for bdf in "${targets[@]}"; do set_compute "$bdf" "$compute_mode"; done
}
check_final() {
    local bdf
    check_modes "${targets[@]}"
    for bdf in "${targets[@]}"; do
        [[ $(compute_of "$bdf") == "$compute_mode" && $(memory_of "$bdf") == NPS4 ]] ||
            die "$bdf did not enter $compute_mode/NPS4."
    done
    check_counts
}
# Ask the driver's compute-mode table whether a mode allows NPS4. This only
# changes what the query files report; it does not touch the hardware.
mode_allows_nps4() {  # mode_allows_nps4 BDF MODE
    local cfg ok=0 saved
    cfg=$(sysfs_of "$1")/compute_partition_config
    [[ -w $cfg/xcp_config && -r $cfg/supported_nps_configs ]] || return 0
    saved=$(< "$cfg/xcp_config")
    printf '%s\n' "$2" > "$cfg/xcp_config"
    grep -qw NPS4 "$cfg/supported_nps_configs" && ok=1
    printf '%s\n' "$saved" > "$cfg/xcp_config"
    (( ok ))
}

# A listed GPU left half-initialized (e.g. the installed driver was loaded after
# a single-GPU memory-mode change) is allowed here: the patched reload below
# runs the shared reset that finishes it. It must be healthy after that reload.
allow_unknown=1
check_modes "${targets[@]}"
allow_unknown=0
# Without a reload only if the loaded patched driver has exactly this list and
# the wanted masking, and every listed GPU is already NPS4.
if configured_driver "$target_list" && mask_matches && all_nps4; then
    stage=compute-only
    set_all_compute
    check_final
    echo "Done: GPUs ${indexes[*]} $compute_mode/NPS4 (no reload needed)."
    exit 0
fi
check_idle
mode_allows_nps4 "${targets[0]}" "$compute_mode" || die "The driver does not allow $compute_mode with NPS4."
[[ -f $patch_file && -d $source_dir ]] || die 'Missing v3 patch or pristine DKMS source.'
(( ! mask_modes )) || [[ -f $mask_patch ]] || die 'Missing mode-masking patch.'
[[ -d /lib/modules/$kernel/build ]] || die 'Missing kernel build headers.'
if [[ -r /sys/kernel/security/lockdown ]]; then
    grep -q '\[none\]' /sys/kernel/security/lockdown || die 'Kernel lockdown blocks this unsigned module.'
fi
read_deps

start_run_dir "gpu$tag-$label-nps4"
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
load_patched "$module" "$target_list"
check_modes "${targets[@]}"

# Listed GPUs that still need the NPS4 change; all get it in one reload.
need=()
for bdf in "${targets[@]}"; do
    [[ $(memory_of "$bdf") == NPS4 ]] || need+=("$bdf")
done
if (( ${#need[@]} )); then
    # Enter the goal compute mode while still NPS1 (both CPX and QPX allow NPS1),
    # so no GPU ever holds a compute mode that NPS4 does not allow.
    stage=compute-before-nps4
    for bdf in "${need[@]}"; do set_compute "$bdf" "$compute_mode"; done
    stage=nps4-request
    queue_memory NPS4 NPS1 "${need[@]}"
    stage=nps4-reload
    send_requests
    # Reload the patched driver even if firmware rejected a request, so the host can initialize.
    load_patched "$module" "$target_list"
    check_modes "${targets[@]}"
    check_requests NPS4 "${need[@]}"
fi

# A reload brings NPS4 GPUs back in CPX; set every listed GPU's compute mode.
stage=compute
set_all_compute
check_final
check_final > "$run_dir/final-modes.txt"
dmesg --color=never > "$run_dir/final-kernel.log"
stage=complete
echo "Done: GPUs ${indexes[*]} $compute_mode/NPS4; all other GPUs SPX/NPS1. No workload tests run."
if (( mask_modes )); then echo "Non-root amd-smi/rocm-smi show the listed GPUs' modes as N/A."; fi
echo "Module: $module"
echo 'This driver is loaded temporarily; automatic boot loading is not configured.'
