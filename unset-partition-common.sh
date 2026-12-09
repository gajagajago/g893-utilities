# Shared body of unset-{cpx,qpx,unk}-nps4.sh. Do not run directly.
# The wrapper sets compute_mode (CPX or QPX) and sources this file with "$@".
# Returns the listed physical GPUs from <compute_mode>/NPS4 to SPX/NPS1. If no
# partitioned GPU remains, puts the installed (stock) AMDGPU driver back;
# otherwise the patched driver stays loaded for the remaining ones.
# Run with all GPUs idle.
base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$(basename -- "$0")
gpu_list=${1:-}
source "$base/partition-lib.sh"

if [[ $gpu_list == --help || $gpu_list == -h ]]; then
    cat <<HELP
Usage: sudo bash $script GPU_LIST

Undoes setup-$label-nps4.sh on the listed physical GPUs. GPU_LIST is a
comma-separated list of positions (0-7) in PCI-address order, e.g. 7 or
0,1,2,3 (7=0000:f6:00.0). Steps, with every GPU idle:
  1. Under the patched driver, queue NPS1 for the listed GPUs only.
  2. Unload; firmware applies the requests for those GPUs only.
  3. Load the patched driver again: its reset fix completes the change.
  4. If no other GPU is still partitioned, unload it and load the installed
     driver (modprobe amdgpu). Otherwise keep the patched driver for the
     remaining partitioned GPUs and restore their compute modes.
  5. Set the listed GPUs' compute modes to SPX.

The patched module is found by matching the loaded driver against builds in
<script-dir>/runs and other <script-dir>/*/source folders. If the installed
driver is loaded while a GPU is still NPS4, the newest such build is used.
Override with: sudo env GPU_MODULE=/path/to/amdgpu.ko bash $script GPU_LIST
Have independent SSH and console/power recovery available.
HELP
    exit 0
fi
if [[ $# != 1 ]] || ! valid_gpu_list "$gpu_list"; then
    echo "Usage: sudo bash $script GPU_LIST (e.g. 7 or 0,1,2,3); see --help." >&2; exit 2
fi
[[ $EUID == 0 ]] || { echo "Run with sudo bash $script $gpu_list." >&2; exit 1; }

init_targets
echo "GPUs ${indexes[*]} = ${targets[*]}; undo $compute_mode/NPS4 -> SPX/NPS1"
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
to_stock() {
    stage=stock-reload
    check_idle
    modprobe -r amdgpu
    modprobe amdgpu
    ! patched_loaded || die 'modprobe loaded a driver with the test parameter; check the installed modules.'
    echo 'Installed driver loaded.'
}
check_final() {
    local bdf
    check_modes "${remaining[@]}"
    for bdf in "${targets[@]}"; do
        [[ $(compute_of "$bdf") == SPX && $(memory_of "$bdf") == NPS1 ]] || die "$bdf did not return to SPX/NPS1."
    done
    for bdf in "${remaining[@]}"; do
        [[ $(compute_of "$bdf") == "${saved_compute[$bdf]}" && $(memory_of "$bdf") == NPS4 ]] ||
            die "Remaining GPU $bdf is not back to ${saved_compute[$bdf]}/NPS4."
    done
    if (( ${#remaining[@]} == 0 )); then
        ! patched_loaded || die 'The patched driver is still loaded.'
    fi
    check_counts
}

# Any GPU may be partitioned now: the listed ones are undone, the others remain.
mapfile -t partitioned < <(partitioned_gpus)
check_modes "${physical[@]}"
undo=() remaining=()
declare -A saved_compute=()
for bdf in "${partitioned[@]}"; do
    if in_list "$bdf" "${targets[@]}"; then
        memory=$(memory_of "$bdf") compute=$(compute_of "$bdf")
        if [[ $memory == NPS4 ]]; then
            [[ $compute == "$compute_mode" ]] ||
                die "$bdf is $compute/NPS4, not $compute_mode/NPS4; use unset-${compute,,}-nps4.sh."
            undo+=("$bdf")
        fi
    else
        remaining+=("$bdf")
        saved_compute[$bdf]=$(compute_of "$bdf")
        [[ $(memory_of "$bdf") == NPS4 ]] ||
            die "$bdf (not listed) is ${saved_compute[$bdf]}/NPS1; include it in the list."
    fi
done
remaining_list=$(join_list "${remaining[@]}")
echo "To undo: ${undo[*]:-none}. Staying partitioned: ${remaining[*]:-none}."

listed_done=1
for bdf in "${targets[@]}"; do
    [[ $(memory_of "$bdf") == NPS1 && $(compute_of "$bdf") == SPX ]] || listed_done=0
done
if (( listed_done )) && { (( ${#remaining[@]} )) || ! patched_loaded; }; then
    check_final
    echo "GPUs ${indexes[*]} are already SPX/NPS1; nothing to do."
    exit 0
fi
check_idle
read_deps
# Keep the loaded masking for the GPUs that stay partitioned.
if mask_loaded; then mask_modes=1; fi
start_run_dir "gpu$tag-$label-unset"

if (( ${#undo[@]} )); then
    module=$(find_module)
    echo "Patched module: $module"
    # Check before any unload: an old single-GPU (v2) build cannot take a list.
    if (( ${#partitioned[@]} > 1 )) && ! module_takes_list "$module"; then
        die "Several GPUs are partitioned but $module takes only one GPU; pass GPU_MODULE= a v3 build."
    fi
    # The loaded patched driver must accept requests for every GPU to undo.
    ok=1
    for bdf in "${undo[@]}"; do loaded_list_has "$bdf" && [[ $(param nps_test_hive_reset) == Y ]] || ok=0; done
    if (( ! ok )); then
        stage=patched-reload
        check_idle
        modprobe -r amdgpu
        load_patched "$module" "$(join_list "${partitioned[@]}")"
        check_modes "${partitioned[@]}"
        for bdf in "${undo[@]}"; do
            [[ $(memory_of "$bdf") == NPS4 ]] || die "$bdf left NPS4 unexpectedly."
        done
    fi

    stage=nps1-request
    queue_memory NPS1 NPS4 "${undo[@]}"
    stage=nps1-reload
    send_requests
    # The patched driver must perform this reload: its reset fix completes the
    # change. The installed driver would leave these GPUs half-initialized.
    # It targets the GPUs that stay partitioned, or the undone ones if none stay.
    load_patched "$module" "${remaining_list:-$(join_list "${undo[@]}")}"
    check_modes "${partitioned[@]}"
    check_requests NPS1 "${undo[@]}"
fi

# With no partitioned GPU left and no request pending, the installed driver is safe.
if (( ${#remaining[@]} == 0 )) && patched_loaded; then to_stock; fi
stage=compute
for bdf in "${targets[@]}"; do set_compute "$bdf" SPX; done
for bdf in "${remaining[@]}"; do set_compute "$bdf" "${saved_compute[$bdf]}"; done
check_final
check_final > "$run_dir/final-modes.txt"
dmesg --color=never > "$run_dir/final-kernel.log"
stage=complete
if (( ${#remaining[@]} )); then
    echo "Done: GPUs ${indexes[*]} SPX/NPS1; still partitioned under the patched driver: ${remaining[*]}."
else
    echo "Done: all eight GPUs SPX/NPS1 under the installed driver."
fi
