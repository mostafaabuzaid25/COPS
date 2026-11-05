# GPU Monitoring

> [← Back to README](../README.md)

## Overview

GPU telemetry uses the same verified-HTTPS Target Agent architecture as ordinary CPU-node telemetry. COPS requests GPU data from the node's Target Agent; the agent then runs `nvidia-smi` **locally on the GPU node**.

Normal GPU monitoring does not require COPS to open an SSH session to the node.

![GPU telemetry collection](infographics/gpu-collection.svg)

See [Data Acquisition and Command Execution](data-acquisition.md) for the complete transport/command model.

## Collection

The structured endpoint is:

```text
GET /api/v1/gpu
```

When `nvidia-smi` is available, the exporter executes a bounded local query similar to:

```bash
nvidia-smi --query-gpu=index,name,uuid,pci.bus_id,driver_version,\
temperature.gpu,utilization.gpu,utilization.memory,memory.total,memory.used,\
power.draw,power.limit,fan.speed,pstate --format=csv,noheader,nounits
```

The full compatibility snapshot can also collect current graphics and memory clocks for the existing parser/data model.

If `nvidia-smi` is absent, the structured endpoint returns an empty GPU list with an explanatory note rather than failing the entire node collection.

## Transport model

![<COPS_MGMT>](infographics/gpu-cops_mgmt-2.svg)

The historical compatibility payload/parser still contains SSH-era naming in places, but that does not mean the default transport is SSH.

There is no SSH collection mode at all: `COPS_USE_HTTP_COLLECTOR`/`COPS_LEGACY_SSH_FALLBACK` are deleted and `cops-collect --ssh` refuses with a retirement error.

## Per-GPU metrics

| Metric | Field | Unit | Description |
|---|---|---|---|
| Index | `index` | — | GPU index |
| Name | `name` / `brand` | — | GPU model |
| UUID | `uuid` | — | GPU UUID |
| PCI bus | `pci` | — | PCI bus ID |
| Driver version | `driver_version` | — | NVIDIA driver version |
| Temperature | `temperature_c` | °C | GPU die temperature |
| Utilization | `utilization_pct` | % | SM utilization |
| Memory utilization | `utilization_memory_pct` | % | Frame-buffer utilization |
| Memory total | `memory_total_mb` | MB | Total VRAM |
| Memory used | `memory_used_mb` | MB | Used VRAM |
| Power draw | `power_w` | W | Current power draw |
| Power limit | `power_limit_w` | W | Configured power limit |
| Fan speed | `fan_pct` | % | Fan duty cycle when exposed |
| Graphics clock | `clock_gr_mhz` | MHz | Compatibility snapshot/current graphics clock when collected |
| Memory clock | `clock_mem_mhz` | MHz | Compatibility snapshot/current memory clock when collected |
| P-state | `pstate` | — | NVIDIA performance state |

## Expected-GPU authority

Slurm GRES remains the scheduler-side authority for whether a Slurm-managed node is expected to contain GPUs.

This distinction matters because a common CPU image may contain `nvidia-smi` even when no usable GPU/driver exists. COPS should not classify every CPU node as a GPU fault merely because `nvidia-smi` cannot return device telemetry.

## GPU status semantics

| Status | Meaning |
|---|---|
| `ok` | GPUs expected/present and telemetry succeeded |
| `not_applicable` | No GPU expected for this node |
| `not_collected` | Current node telemetry unavailable |
| `nvidia_smi_failed` | GPU expected but local `nvidia-smi` did not return usable telemetry |

Missing data is represented as unavailable/status metadata, not silently converted to zero utilization.

## UI model

The node drawer renders GPU evidence only when the normalized node model indicates GPU hardware/expectation. UI cards may show utilization, memory, temperature, power, fan, PCI identity, and status badges.

The browser does not execute `nvidia-smi`; it renders normalized snapshot/live-exporter data produced on the managed node.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [Slurm](slurm.md)
- [Node Viewer](node-viewer.md)
