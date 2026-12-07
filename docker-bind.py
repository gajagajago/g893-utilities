#!/usr/bin/env python3
"""Run a Docker container that sees only one physical GPU and all its partitions.

Usage: docker-bind.py GPU_INDEX [COMMAND ...]

GPU_INDEX is the physical GPU, 0-7, in PCI order (the same numbering as the
setup-*/unset-* scripts). Every partition of that GPU in its current compute
mode is passed in: 1 in SPX, 2 in DPX, 4 in QPX, 8 in CPX. With no COMMAND,
the container starts bash. This folder is mounted read-only at /test.
Set DOCKER_IMAGE to use another image (default: ROCm 7.2.4).
"""
import os
import pathlib
import subprocess
import sys

IMAGE = os.environ.get('DOCKER_IMAGE', 'rocm/dev-ubuntu-24.04:7.2.4-complete')
PARTITIONS = {'SPX': 1, 'DPX': 2, 'QPX': 4, 'CPX': 8}  # MI300X: 8 XCDs per GPU

if len(sys.argv) < 2 or sys.argv[1] in ('-h', '--help'):
    print(__doc__.strip())
    raise SystemExit(0 if len(sys.argv) > 1 else 2)
index = sys.argv[1]
if not (index.isdigit() and 0 <= int(index) <= 7):
    raise SystemExit(f'GPU index must be 0-7, got {index!r}')

root = pathlib.Path(__file__).resolve().parent
physical = sorted(p.parent for p in
                  pathlib.Path('/sys/bus/pci/devices').glob('*/current_memory_partition'))
if len(physical) != 8:
    raise SystemExit(f'Expected eight physical GPUs, found {len(physical)}')
device = physical[int(index)]
bdf = device.name  # e.g. 0000:f6:00.0


def read_mode(name):
    """A mode file; setup-unk-nps4.sh shows N/A to non-root, so ask sudo then."""
    text = (device / name).read_text().strip()
    if text == 'N/A':
        text = subprocess.check_output(['sudo', '-n', 'cat', str(device / name)],
                                       text=True).strip()
    return text


compute = read_mode('current_compute_partition')
memory = read_mode('current_memory_partition')
if compute not in PARTITIONS:
    raise SystemExit(f'GPU {index} ({bdf}) has unexpected compute mode {compute!r}')

# Partitions of one GPU share its PCI bus/device number and differ in function.
domain = int(bdf[:4], 16)
location = int(bdf[5:7], 16) << 8 | int(bdf[8:10], 16) << 3
minors = []
for node in pathlib.Path('/sys/class/kfd/kfd/topology/nodes').glob('*'):
    if (node / 'gpu_id').read_text().strip() == '0':  # CPU node
        continue
    props = dict(line.split(maxsplit=1)
                 for line in (node / 'properties').read_text().splitlines())
    if int(props['domain']) == domain and int(props['location_id']) & ~7 == location:
        minors.append(int(props['drm_render_minor']))
minors = sorted(set(minors))
if len(minors) != PARTITIONS[compute]:
    raise SystemExit(f'GPU {index} ({bdf}) is {compute}: expected '
                     f'{PARTITIONS[compute]} partitions, found {len(minors)}: {minors}')

command = ['sudo', 'docker', 'run', '--rm', '-i']
if os.isatty(0) and os.isatty(1):
    command.append('-t')
command.append('--device=/dev/kfd')
command += [f'--device=/dev/dri/renderD{minor}' for minor in minors]
command += ['--mount', f'type=bind,src={root},dst=/test,readonly', IMAGE]
command += sys.argv[2:] or ['bash']
print(f'GPU {index} ({bdf}, {compute}/{memory}): render nodes {minors}', flush=True)
raise SystemExit(subprocess.call(command))
