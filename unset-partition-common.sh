# Shared body of unset-cpx-nps4.sh and unset-qpx-nps4.sh. Do not run directly.
# The wrapper sets compute_mode (CPX or QPX) and sources this file with "$@".
# Returns one physical GPU from <compute_mode>/NPS4 to SPX/NPS1 and puts the
# installed (stock) AMDGPU driver back. Run with all GPUs idle.
base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$(basename -- "$0")
index=${1:-}
source "$base/partition-lib.sh"

if [[ $index == --help || $index == -h ]]; then
    cat <<HELP
Usage: sudo bash $script GPU_INDEX

Undoes setup-${compute_mode,,}-nps4.sh on the physical GPU at GPU_INDEX (0-7, PCI-address
order; 7=0000:f6:00.0). Steps, with every GPU idle:
  1. Under the patched driver, queue NPS1 for this GPU only.
  2. Unload; firmware applies the request for this GPU only.
  3. Load the patched driver again: its reset fix completes the change.
  4. Unload it and load the installed driver (modprobe amdgpu).
  5. Set the GPU's compute mode to SPX.
Ends with all eight GPUs SPX/NPS1 under the installed driver.

The patched module is found by matching the loaded driver against builds in
<script-dir>/runs and other <script-dir>/*/source folders. If the installed
driver is loaded while the GPU is still NPS4, the newest such build is used.
Override with: sudo env GPU_MODULE=/path/to/amdgpu.ko bash $script GPU_INDEX
Have independent SSH and console/power recovery available.
HELP
    exit 0
fi
[[ $# == 1 && $index =~ ^[0-7]$ ]] || { echo "Usage: sudo bash $script GPU_INDEX (0-7); see --help." >&2; exit 2; }
[[ $EUID == 0 ]] || { echo "Run with sudo bash $script $index." >&2; exit 1; }

init_target
echo "GPU $index = $target; undo $compute_mode/NPS4 -> SPX/NPS1, installed driver"
trap on_exit EXIT
preflight_common

# The patched module file: the one matching the loaded driver if it is patched,
# otherwise GPU_MODULE or the newest patched build on disk.
find_module() {
    local m loaded= newest=
    if [[ -n ${GPU_MODULE:-} ]]; then
        check_module "$GPU_MODULE"; echo "$GPU_MODULE"; return
    fi
    patched_loaded && loaded=$(< /sys/module/amdgpu/srcversion)
    for m in $(ls -t "$base"/runs/*/source/amd/amdgpu/amdgpu.ko "$base"/*/source/amd/amdgpu/amdgpu.ko 2>/dev/null); do
        modinfo -F parm "$m" 2>/dev/null | grep -q '^nps_test_bdf:' || continue
        if [[ -n $loaded ]]; then
            [[ $(modinfo -F srcversion "$m") == "$loaded" ]] || continue
        fi
        newest=$m; break
    done
    [[ -n $newest ]] || die 'No matching patched module found; pass GPU_MODULE=/path/to/amdgpu.ko.'
    check_module "$newest"
    echo "$newest"
}
check_final() {
    local total mine
    check_modes
    [[ $(< "$sysfs/current_compute_partition") == SPX &&
       $(< "$sysfs/current_memory_partition") == NPS1 ]] || die "$target did not return to SPX/NPS1."
    ! patched_loaded || die 'The patched driver is still loaded.'
    read -r total mine < <(count_partitions)
    echo "Logical GPUs: $total total, $mine on $target"
    [[ $total == 8 && $mine == 1 ]] || die "Expected 8 logical GPUs, one per physical GPU; found $total ($mine on $target)."
}
to_stock() {
    stage=stock-reload
    check_idle
    modprobe -r amdgpu
    modprobe amdgpu
    ! patched_loaded || die 'modprobe loaded a driver with the test parameter; check the installed modules.'
    echo 'Installed driver loaded.'
}

check_modes
memory=$(< "$sysfs/current_memory_partition")
compute=$(< "$sysfs/current_compute_partition")
if [[ $memory == NPS4 && $compute != "$compute_mode" ]]; then
    die "$target is $compute/NPS4, not $compute_mode/NPS4; use unset-${compute,,}-nps4.sh."
fi
if [[ $memory == NPS1 ]] && ! patched_loaded && [[ $compute == SPX ]]; then
    check_final
    echo "$target is already SPX/NPS1 under the installed driver; nothing to do."
    exit 0
fi
check_idle
read_deps
start_run_dir "gpu$index-${compute_mode,,}-unset"

if [[ $memory == NPS4 ]]; then
    module=$(find_module)
    echo "Patched module: $module"
    if ! configured_driver; then
        stage=patched-reload
        check_idle
        modprobe -r amdgpu
        load_patched "$module"
        check_modes
        [[ $(< "$sysfs/current_memory_partition") == NPS4 ]] || die "$target left NPS4 unexpectedly."
    fi

    stage=nps1-request
    check_idle
    queued=1 cancel_mode=NPS4
    printf 'NPS1\n' > "$sysfs/current_memory_partition"
    dmesg --color=never > "$run_dir/queued-kernel.log"
    has_log "$run_dir/queued-kernel.log" "queued per-device mode=1" || die 'Missing target queue log.'

    stage=nps1-reload
    modprobe -r amdgpu
    queued=0
    dmesg --color=never > "$run_dir/request-kernel.log"
    # The patched driver must perform this reload: its reset fix completes the
    # single-GPU change. The installed driver would leave this GPU half-initialized.
    load_patched "$module"
    check_modes
    [[ $(< "$sysfs/current_memory_partition") == NPS1 ]] || die "$target did not return to NPS1."
    has_log "$run_dir/request-kernel.log" "firmware request NPS1 returned 0" || die 'Missing firmware success log.'
fi

# Now NPS1 everywhere with no request pending: the installed driver is safe.
patched_loaded && to_stock
check_modes
stage=compute
set_compute SPX
check_final
check_final > "$run_dir/final-modes.txt"
dmesg --color=never > "$run_dir/final-kernel.log"
stage=complete
echo "Done: all eight GPUs SPX/NPS1 under the installed driver."
