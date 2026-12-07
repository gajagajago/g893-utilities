# Per-GPU partitioning on the MI300X host

Scripts to put **one** physical GPU into CPX/NPS4 or QPX/NPS4 while the other
seven stay SPX/NPS1. A masked QPX variant makes the GPU's modes show as N/A in
`amd-smi` and `rocm-smi` for non-root users.

The installed AMDGPU driver can only change the memory mode (NPS) of all eight
GPUs together, because they are linked as one XGMI hive. These scripts build a
patched copy of the driver from the installed source, load it in place of the
installed one, and use it to change just the chosen GPU. The patched driver
lives in memory only: the installed driver, modprobe settings, and boot
configuration are not changed, and a reboot loads the installed driver again.

## Current state (2026-12-07)

- GPU 7 (`0000:f6:00.0`) is QPX/NPS4, set up with `setup-unk-nps4.sh`, so
  non-root `amd-smi`/`rocm-smi` show its modes as N/A. The other seven GPUs are
  SPX/NPS1. Together they show up as 11 logical GPUs (4 on GPU 7, 1 on each of
  the others).
- The patched driver that is loaded was built in
  `runs/gpu7-unk-nps4-20261207T172429Z.KskWZh/`. Keep that folder: the unset
  script finds the patched driver there. It is owned by root.

## Requirements

- Kernel `6.8.0-149-generic` and driver source
  `/usr/src/amdgpu-7.2.3-2428518.24.04` (AMDGPU 7.2.3). The scripts refuse to
  run on any other kernel. After a kernel or driver update, update both paths
  in `partition-lib.sh` and check that `v2-dkms.patch` still applies.
- Kernel lockdown off (the patched driver is unsigned).
- All eight GPUs idle: every run reloads the driver for the whole hive. The
  scripts refuse to start while any GPU device is open.
- The GPUs you are not changing must be SPX/NPS1.
- A second SSH session and out-of-band console/power control, in case the
  driver fails to initialize.

## GPU numbering

Scripts take the physical GPU's position in PCI-address order:

| Index | PCI address  | Index | PCI address  |
|-------|--------------|-------|--------------|
| 0     | 0000:06:00.0 | 4     | 0000:86:00.0 |
| 1     | 0000:16:00.0 | 5     | 0000:96:00.0 |
| 2     | 0000:66:00.0 | 6     | 0000:e6:00.0 |
| 3     | 0000:76:00.0 | 7     | 0000:f6:00.0 |

This matches the amd-smi index only while every GPU is in SPX mode.

## Usage

```bash
sudo bash setup-qpx-nps4.sh 7    # GPU 7 -> QPX/NPS4 (4 logical GPUs)
sudo bash setup-cpx-nps4.sh 7    # GPU 7 -> CPX/NPS4 (8 logical GPUs)
sudo bash setup-unk-nps4.sh 7    # GPU 7 -> QPX/NPS4, modes shown as N/A (masked)
sudo bash unset-qpx-nps4.sh 7    # GPU 7 QPX/NPS4 -> SPX/NPS1, installed driver
sudo bash unset-cpx-nps4.sh 7    # GPU 7 CPX/NPS4 -> SPX/NPS1, installed driver
sudo bash unset-unk-nps4.sh 7    # GPU 7 masked QPX/NPS4 -> SPX/NPS1, installed driver
./docker-bind.py 7 [COMMAND ...] # container that sees only GPU 7's partitions
```

Each script has `--help`. Setup options (pass with `sudo env NAME=value ...`):
`GPU_WORK_ROOT` (build/log folder, default `runs/`) and `GPU_JOBS` (build
parallelism, default 8). Unset accepts `GPU_MODULE=/path/to/amdgpu.ko` to name
the patched driver explicitly.

### What setup does

1. Checks the kernel, that all GPUs are idle, and that the driver allows the
   chosen compute mode with NPS4.
2. Copies the installed driver source into a new `runs/` folder, applies
   `v2-dkms.patch`, and builds it (a few minutes).
3. Unloads the installed driver and loads the patched one.
4. Sets the GPU's compute mode (QPX or CPX) while it is still NPS1, then queues
   NPS4 for that GPU only.
5. Unloads the driver (firmware applies the NPS4 request to that GPU only) and
   loads the patched driver again, which completes the change.
6. Checks the final modes and the number of logical GPUs (7 + 4 for QPX,
   7 + 8 for CPX).

If the patched driver is already loaded and the GPU is already NPS4, setup only
changes the compute mode, without a reload. Switching between QPX/NPS4 and
CPX/NPS4 therefore needs no reload.

### Masked QPX (setup-unk-nps4.sh)

Same as `setup-qpx-nps4.sh`, but the build also applies `mask-dkms.patch` and
the driver is loaded with `nps_test_mask_modes=1`. Then, for users without root:

- `amd-smi` shows GPU 7's Partition-Mode as `N/A`, like partitions 8-10.
- `rocm-smi` shows its Partitions column as `N/A, N/A, 0`.
- GPU 7's compute-mode and memory-mode files read `N/A`.

It is still QPX/NPS4 in effect. The masking is not hidden:

- Root (`sudo amd-smi`, the scripts) sees the real QPX/NPS4.
- Every driver load writes a kernel-log line saying the modes are shown as N/A.
- The three extra devices (f6:00.1 to f6:00.3) are still listed, so 4
  partitions are visible. The partition-config file
  (`compute_partition_config/xcp_config`) still reads QPX.

If the unmasked QPX driver is loaded, `setup-unk-nps4.sh` reloads the driver
(the GPU stays NPS4, so no memory-mode change), and `setup-qpx-nps4.sh` does
the same in reverse. Either way all eight GPUs must be idle.

### What unset does

1. Loads the patched driver if needed (found by matching builds in `runs/`).
2. Queues NPS1 for that GPU only and unloads the driver; firmware applies it.
3. Loads the patched driver again to complete the change. The installed driver
   cannot do this step: it would leave the GPU half-initialized.
4. Unloads the patched driver, loads the installed one, and sets the GPU to SPX.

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
| `setup-cpx-nps4.sh`, `unset-cpx-nps4.sh` | Not yet run live. |
| `setup-unk-nps4.sh 7` | Works (2026-12-07), run from unmasked QPX/NPS4: one driver reload, GPU 7 stayed NPS4, 11 logical GPUs, no kernel errors. Non-root `amd-smi` shows `N/A`, `rocm-smi` shows `N/A, N/A, 0`; root sees QPX/NPS4. |
| `unset-unk-nps4.sh` | Not yet run live. |
| `docker-bind.py` | Works on GPU 7 (QPX, 4 partitions) and GPU 0 (SPX, 1). |

Only GPU 7 has been tested.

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

**Copies between the partitioned GPU and the other GPUs may return wrong data.**
In the earlier CPX/NPS4 test on driver 6.16.13, copying from GPU 7 to another
GPU gave wrong data from the first 4 KiB boundary, while copies within GPU 7 and
among the other seven GPUs were correct. This has not been retested on 7.2.3.
Treat the partitioned GPU as an isolated device.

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

## The patch

`v2-dkms.patch` changes only `amd/amdgpu/amdgpu_gmc.c` and adds two load
options, both off by default:

- `nps_test_bdf=<PCI address>`: memory-mode requests apply to that GPU only.
  Requests on other GPUs are refused, and the firmware request is checked
  again just before it is sent. Writing the current mode cancels a queued
  request. Kernel log lines start with `NPS-TEST:`.
- `nps_test_hive_reset=1`: on every load, all GPUs in the hive take part in the
  shared reset that completes a memory-mode change. The installed driver
  assumes all GPUs change together, so without this a single changed GPU is
  left half-initialized.

`v2-upstream.patch` is the same change against a Linux kernel tree.

`mask-dkms.patch` applies on top of `v2-dkms.patch` (masked variant only) and
adds `nps_test_mask_modes=1`: GPU `nps_test_bdf`'s compute-mode and memory-mode
files read `N/A` to readers without root rights (`CAP_SYS_ADMIN`). It changes
`amdgpu_gmc.c`, `amdgpu_gmc.h` and `amdgpu_gfx.c`.

## Files

| File | Purpose |
|------|---------|
| `setup-{qpx,cpx,unk}-nps4.sh`, `unset-{qpx,cpx,unk}-nps4.sh` | Entry points; each sets the compute mode (and masking for `unk`) and runs a shared script. |
| `setup-partition-common.sh`, `unset-partition-common.sh` | Shared setup and unset steps. |
| `partition-lib.sh` | Shared checks and helpers; holds the kernel and driver source paths. |
| `v2-dkms.patch`, `v2-upstream.patch`, `mask-dkms.patch` | The driver patches (see above). |
| `docker-bind.py` | Container bound to one GPU's partitions. |
| `check_gpu.cpp` | HIP correctness test: memory and kernel checks per logical GPU (`local`), copies between every pair (`peer`), concurrent load (`stress SECONDS`). Build with `hipcc check_gpu.cpp -o check_gpu`. It requires at least 8 logical GPUs, so it fails inside a QPX container. |
| `snapshot.py` | Saves GPU modes and the GPU list to `<label>-state.json`. Its kernel-log step still reads a file from the old test that has been deleted. |
| `test_nps_routing.py` | Offline test of the patched functions with fake hardware. Its source paths still point to deleted 6.16.13 copies, so it does not run as is. |
| `runs/` | Build folders and logs, one per run (not in git). |
