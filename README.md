# Per-GPU partitioning on the MI300X host

Scripts to put a chosen set of physical GPUs (one, several, or all eight) into
CPX/NPS4 or QPX/NPS4 while the others stay SPX/NPS1. A masked QPX variant makes
the chosen GPUs' modes show as N/A in `amd-smi` and `rocm-smi` for non-root users.

The installed AMDGPU driver can only change the memory mode (NPS) of all eight
GPUs together, because they are linked as one XGMI hive. These scripts build a
patched copy of the driver from the installed source, load it in place of the
installed one, and use it to change just the chosen GPUs. The patched driver
lives in memory only: the installed driver, modprobe settings, and boot
configuration are not changed, and a reboot loads the installed driver again.

## Requirements

- Kernel `6.8.0-149-generic` and driver source
  `/usr/src/amdgpu-7.2.3-2428518.24.04` (AMDGPU 7.2.3). The scripts refuse to
  run on any other kernel. After a kernel or driver update, update both paths
  in `partition-lib.sh` and check that `v3-dkms.patch` still applies.
- Kernel lockdown off (the patched driver is unsigned).
- All eight GPUs idle: every run reloads the driver for the whole hive. The
  scripts refuse to start while any GPU device is open, including other
  users' jobs.
- GPUs not in the list must be SPX/NPS1.
- A second SSH session and out-of-band console/power control, in case the
  driver fails to initialize.

## GPU numbering

Scripts take a comma-separated list of physical GPU positions in PCI-address
order, e.g. `7`, `0,1,2,3`, or `0,1,2,3,4,5,6,7`:

| Index | PCI address  | Index | PCI address  |
|-------|--------------|-------|--------------|
| 0     | 0000:06:00.0 | 4     | 0000:86:00.0 |
| 1     | 0000:16:00.0 | 5     | 0000:96:00.0 |
| 2     | 0000:66:00.0 | 6     | 0000:e6:00.0 |
| 3     | 0000:76:00.0 | 7     | 0000:f6:00.0 |

This matches the amd-smi index only while every GPU is in SPX mode.

## Usage

```bash
sudo bash setup-qpx-nps4.sh 0,1,2,3  # GPUs 0-3 -> QPX/NPS4 (4 logical GPUs each)
sudo bash setup-cpx-nps4.sh 7        # GPU 7 -> CPX/NPS4 (8 logical GPUs)
sudo bash setup-unk-nps4.sh 4,5,6,7  # GPUs 4-7 -> QPX/NPS4, modes shown as N/A (masked)
sudo bash unset-qpx-nps4.sh 0,1      # GPUs 0,1 QPX/NPS4 -> SPX/NPS1
sudo bash unset-cpx-nps4.sh 7        # GPU 7 CPX/NPS4 -> SPX/NPS1
sudo bash unset-unk-nps4.sh 4,5,6,7  # masked GPUs 4-7 QPX/NPS4 -> SPX/NPS1
./docker-bind.py 7 [COMMAND ...]     # container that sees only GPU 7's partitions
```

The setup list is the **full set** of GPUs that should be partitioned
afterwards. To add GPUs 0-3 while GPU 7 is already QPX/NPS4, run
`setup-qpx-nps4.sh 0,1,2,3,7`; setup refuses a list that leaves out an
already-partitioned GPU. All listed GPUs get the same compute mode, and all
the memory-mode changes happen in one driver reload.

Each script has `--help`. Setup options (pass with `sudo env NAME=value ...`):
`GPU_WORK_ROOT` (build/log folder, default `runs/`) and `GPU_JOBS` (build
parallelism, default 8). Unset accepts `GPU_MODULE=/path/to/amdgpu.ko` to name
the patched driver explicitly.

### What setup does

1. Checks the kernel, the modes (GPUs not listed must be SPX/NPS1), that all
   GPUs are idle, and that the driver allows the chosen compute mode with NPS4.
2. Copies the installed driver source into a new `runs/` folder, applies
   `v3-dkms.patch`, and builds it (a few minutes).
3. Unloads the current driver and loads the patched one for the listed GPUs.
4. For each listed GPU still in NPS1: sets its compute mode (QPX or CPX), then
   queues NPS4 for it.
5. Unloads the driver (firmware applies the NPS4 requests to the listed GPUs
   only) and loads the patched driver again, which completes the change.
6. Sets every listed GPU's compute mode (a reload brings NPS4 GPUs back in
   CPX), then checks the modes and that each GPU shows the right number of
   logical GPUs (1 in SPX, 4 in QPX, 8 in CPX), and the total.

If the patched driver is already loaded for exactly this list and every listed
GPU is NPS4, setup only changes compute modes, without a reload. Switching
between QPX/NPS4 and CPX/NPS4 therefore needs no reload.

### Masked QPX (setup-unk-nps4.sh)

Same as `setup-qpx-nps4.sh`, but the build also applies `mask-dkms.patch` and
the driver is loaded with `nps_test_mask_modes=1`. Then, for users without root:

- `amd-smi` shows each listed GPU's Partition-Mode as `N/A`, like its extra
  partitions.
- `rocm-smi` shows their Partitions column as `N/A, N/A, 0`.
- Their compute-mode and memory-mode files read `N/A`.

It is still QPX/NPS4 in effect. The masking is not hidden:

- Root (`sudo amd-smi`, the scripts) sees the real QPX/NPS4.
- Every driver load writes a kernel-log line saying the modes are shown as N/A.
- The extra partition devices (e.g. f6:00.1 to f6:00.3) are still listed, so
  the partition count is visible. The partition-config file
  (`compute_partition_config/xcp_config`) still reads QPX.

If the unmasked QPX driver is loaded, `setup-unk-nps4.sh` reloads the driver
(the GPU stays NPS4, so no memory-mode change), and `setup-qpx-nps4.sh` does
the same in reverse. Either way all eight GPUs must be idle.

### What unset does

1. Loads the patched driver if needed (found by matching builds in `runs/`).
2. Queues NPS1 for the listed GPUs only and unloads the driver; firmware
   applies it.
3. Loads the patched driver again to complete the change. The installed driver
   cannot do this step: it would leave the GPUs half-initialized.
4. If no GPU is still partitioned, unloads the patched driver and loads the
   installed one. Otherwise the patched driver stays loaded for the GPUs not
   listed, and their compute modes are restored (masking too, if it was on).
5. Sets the listed GPUs to SPX.

### docker-bind.py

Starts the ROCm 7.2.4 container (`rocm/dev-ubuntu-24.04:7.2.4-complete`;
override with `DOCKER_IMAGE`) with only the chosen GPU's partitions: 1 in SPX,
2 in DPX, 4 in QPX, 8 in CPX. It stops if it finds a different number. This
folder is mounted read-only at `/test`. With no command it opens `bash`.
If the modes are masked, it reads the real ones through `sudo`.

## Test status

| Script | Result |
|--------|--------|
| `setup-qpx-nps4.sh 7` | Works (2026-12-07): QPX/NPS4, 11 logical GPUs, firmware request went to GPU 7 only, clean kernel log. |
| `unset-qpx-nps4.sh 7` | **Failed** (2026-12-07); see below. |
| `unset-unk-nps4.sh 7` | Works (2026-12-09): all eight GPUs back to SPX/NPS1 under the installed driver. |
| `setup-cpx-nps4.sh`, `unset-cpx-nps4.sh` | Not yet run live to completion. A `unset-cpx-nps4.sh 7` run on 2026-12-09 stopped safely before reloading because another user's job had the GPUs open. |
| `setup-unk-nps4.sh 7` | Works (2026-12-07), run from unmasked QPX/NPS4: one driver reload, GPU 7 stayed NPS4, 11 logical GPUs, no kernel errors. Non-root `amd-smi` shows `N/A`, `rocm-smi` shows `N/A, N/A, 0`; root sees QPX/NPS4. |
| `setup-unk-nps4.sh 0,1,2,3,7` | Works (2026-12-09), run with GPU 7 already masked QPX/NPS4: GPUs 0-3 changed to NPS4 in one reload, firmware requests went to those four only, 23 logical GPUs, no kernel errors. |
| Unset with a list of several GPUs | Works. |
| `docker-bind.py` | Works on GPU 7 (QPX, 4 partitions) and GPU 0 (SPX, 1). |

## Known problems

**Unset can crash the driver.** On 2026-12-07, `unset-qpx-nps4.sh 7` got as far
as firmware accepting the NPS1 request for GPU 7. On the following reload of
the patched driver, GPU 6 (`0000:e6:00.0`) failed to initialize
("SMU: No response"), so the reset that completes the change never ran.
Unloading the driver after that hit a kernel crash (in
`amdgpu_ras_mgr_sw_fini`), the driver was stuck mid-unload, and the host had to
be rebooted. After the reboot all eight GPUs were SPX/NPS1 under the installed
driver. Kernel log: `runs/gpu7-qpx-unset-20261207T164205Z.alSP93/oops-kernel.log`.
The cause is not known, so treat returning a GPU to NPS1 as unproven.

**Copies between an NPS4 GPU and an NPS1 GPU return wrong data.** Tested on
2026-12-09 (driver 7.2.3) by copying 16 MiB between every pair of logical GPUs,
both with the copy engine (`hipMemcpyPeer`) and with a kernel on the receiving
GPU reading the other GPU's memory. Every pair verified word by word:

| Pair | Result |
|------|--------|
| Partitions of the same physical GPU | All pass |
| NPS4 GPU to another NPS4 GPU | All pass (320 directed pairs each way of copying) |
| NPS1 GPU to NPS1 GPU | All pass |
| NPS4 GPU to/from NPS1 GPU | **All fail**, both directions and both ways of copying: 3/4 of the data reads back as all-ones (0xffffffff) |

The same pattern held with only GPU 7 in NPS4. Copies are fine as long as both
GPUs are in the same memory mode, so give jobs that copy between GPUs only GPUs
from one group.

## Recovery

- **Never force-unload the driver** (`rmmod -f`), and don't unbind PCI devices.
- If a script stops after queuing a memory-mode request but before unloading,
  it cancels the request automatically. Check the log for "Cancelled".
- Each run's logs are in its `runs/` folder: `setup.log`, kernel logs from
  each step, and the modes before and after.
- If a driver reload leaves any GPU uninitialized (its compute mode reads
  UNKNOWN, or the kernel log shows initialization errors), stop. Do not unload
  or reload the driver again; save the kernel log and reboot through the
  console. Then check that all eight GPUs are present and what modes they report
  before running anything else.
- `amd-smi reset -r` reloads the *installed* driver, not the patched one, so
  don't use it while a GPU is in NPS4.
- **While the patched driver is loaded, change memory modes only through these
  scripts.** `amd-smi set --memory-partition` on one GPU queues a single-GPU
  request; if the driver is then reloaded with `modprobe amdgpu` (the installed
  driver), firmware applies the request but the installed driver never runs the
  reset that completes it, and the GPU is left half-initialized: its compute mode
  reads UNKNOWN and it has no usable partitions. This happened to GPU 7 on
  2026-12-26. To recover, run a setup script with that GPU in the list: setup
  accepts a listed GPU whose compute mode is UNKNOWN, and its first reload of the
  patched driver runs the shared reset that finishes the pending change.

## The patch

`v3-dkms.patch` changes only `amd/amdgpu/amdgpu_gmc.c` and adds two load
options, both off by default:

- `nps_test_bdf=<PCI address>[,<PCI address>...]`: memory-mode requests apply
  to each listed GPU separately.
  Requests on other GPUs are refused, and the firmware request is checked
  again just before it is sent. Writing the current mode cancels a queued
  request. Kernel log lines start with `NPS-TEST:`.
- `nps_test_hive_reset=1`: on every load, all GPUs in the hive take part in the
  shared reset that completes a memory-mode change. The installed driver
  assumes all GPUs change together, so without this a single changed GPU is
  left half-initialized.

v3 differs from the earlier v2 patch only in accepting a list; v2 builds (one
GPU only) can still be loaded for single-GPU lists. `v2-upstream.patch` is the
v2 change against a Linux kernel tree; it has not been updated for lists.

`mask-dkms.patch` applies on top of `v3-dkms.patch` (masked variant only) and
adds `nps_test_mask_modes=1`: the listed GPUs' compute-mode and memory-mode
files read `N/A` to readers without root rights (`CAP_SYS_ADMIN`). It changes
`amdgpu_gmc.c`, `amdgpu_gmc.h` and `amdgpu_gfx.c`.

## Files

| File | Purpose |
|------|---------|
| `setup-{qpx,cpx,unk}-nps4.sh`, `unset-{qpx,cpx,unk}-nps4.sh` | Entry points; each sets the compute mode (and masking for `unk`) and runs a shared script. |
| `setup-partition-common.sh`, `unset-partition-common.sh` | Shared setup and unset steps. |
| `partition-lib.sh` | Shared checks and helpers; holds the kernel and driver source paths. |
| `v3-dkms.patch`, `mask-dkms.patch`, `v2-upstream.patch` | The driver patches (see above). |
| `docker-bind.py` | Container bound to one GPU's partitions. |
| `check_gpu.cpp` | HIP correctness test: memory and kernel checks per logical GPU (`local`), copies between every pair (`peer`), concurrent load (`stress SECONDS`). Build with `hipcc check_gpu.cpp -o check_gpu`. It requires at least 8 logical GPUs, so it fails inside a QPX container. |
| `snapshot.py` | Saves GPU modes and the GPU list to `<label>-state.json`. Its kernel-log step still reads a file from the old test that has been deleted. |
| `test_nps_routing.py` | Offline test of the patched functions with fake hardware. Its source paths still point to deleted 6.16.13 copies, so it does not run as is. |
| `runs/` | Build folders and logs, one per run (not in git). |
