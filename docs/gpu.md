# GPU Monitoring

> [← Back to README](../README.md)

## Overview

GPU telemetry is collected via `nvidia-smi` during the SSH probe pass. The
probe runs `nvidia-smi --query-gpu` with a CSV format that captures per-GPU
metrics in a single invocation. GPU data is only meaningful on nodes where
Slurm's `Gres` advertises GPUs.

## Collection

The SSH probe (`COPS_SSH_PROBE`) includes:

```bash
nvidia-smi --query-gpu=index,name,uuid,pci.bus_id,driver_version,\
temperature.gpu,utilization.gpu,utilization.memory,memory.total,memory.used,\
power.draw,power.limit,fan.speed,clocks.current.graphics,clocks.current.memory,\
pstate --format=csv,noheader,nounits
```

Output is parsed by `cops_parse_nvidia_smi()` into a structured GPU record.

## Per-GPU metrics

| Metric | Field | Unit | Description |
|---|---|---|---|
| Index | `index` | — | GPU index (0-based) |
| Name | `name` / `brand` | — | GPU model name (e.g. L40S, H200) |
| UUID | `uuid` | — | GPU UUID |
| PCI bus | `pci` | — | PCI bus ID |
| Driver version | `driver_version` | — | NVIDIA driver version |
| Temperature | `temperature_c` | °C | GPU die temperature |
| Utilization | `utilization_pct` | % | SM utilization |
| Memory utilization | `utilization_memory_pct` | % | Frame buffer utilization |
| Memory total | `memory_total_mb` | MB | Total VRAM |
| Memory used | `memory_used_mb` | MB | Used VRAM |
| Power draw | `power_w` | W | Current power consumption |
| Power limit | `power_limit_w` | W | Configured power cap |
| Fan speed | `fan_pct` | % | Fan duty cycle |
| Graphics clock | `clock_gr_mhz` | MHz | Current graphics clock |
| Memory clock | `clock_mem_mhz` | MHz | Current memory clock |
| P-state | `pstate` | — | Performance state (P0–P12) |

## GPU card diagram

The node drawer's **Overview** and **Topology** tabs render a **CSS-based GPU card diagram** for each
GPU, showing a top-down PCB view:

| Component | Visual | Data source |
|---|---|---|
| GPU die (center) | Colored by utilization (green/amber/red); shows util% and temp | `utilization_pct`, `temperature_c` |
| VRAM modules (around die) | 8 modules colored by memory usage | `utilization_memory_pct`, `memory_used_mb`, `memory_total_mb` |
| Fan | Animated rotation; speed scales with fan% | `fan_pct` |
| Power connector | Colored by power/cap ratio | `power_w`, `power_limit_w` |
| PCIe gold fingers | Bottom of card | `pci` |

All components have hover tooltips with live values.

## Progress bars

Each GPU card includes labeled progress bars with the numeric value rendered
inside the fill:

| Bar | Metric | Max | Palette |
|---|---|---|---|
| Utilization | `utilization_pct` | 100 | activity (blue) |
| Memory | `utilization_memory_pct` | 100 | load (green→red) |
| Temperature | `temperature_c` | 100 | load (green→red) |
| Power | `power_w` | `power_limit_w` | activity (blue) |
| Fan Speed | `fan_pct` | 100 | activity (blue) |

Bar color thresholds: ≥90% = red (bad), ≥75% = amber (warn), otherwise green
(good). Text is always visible alongside color — color is never the only
signal.

## Badges

Each GPU card displays status badges:

| Badge | Condition | Kind |
|---|---|---|
| BUSY | Utilization > 0 | good |
| ACTIVE | Memory utilization > 0 (but GPU idle) | neutral |
| IDLE | P-state ≠ P0 | muted |
| AVAILABLE | Otherwise | good |
| CRITICAL | Temperature ≥ 85°C | bad |
| WARNING | Temperature ≥ 70°C | warn |
| NORMAL | Temperature < 70°C | good |
| PEAK | Power/cap ≥ 90% | bad |
| HIGH | Power/cap ≥ 70% | warn |
| NEAR FULL | Memory ≥ 90% | bad |
| FREE | Memory = 0% | good |

## Aggregate metrics

The GPU card section also shows aggregate progress bars across all GPUs on the node:

| Metric | Calculation |
|---|---|
| Mean Utilization | Average of `utilization_pct` across all GPUs |
| Max Utilization | Maximum `utilization_pct` |
| Max Temperature | Maximum `temperature_c` |
| Total Power | Sum of `power_w` across all GPUs |

## CPU-only nodes

CPU-only nodes show **"CPU NODE"** with the message "No GPUs on this node."
The GPU card diagram is **not rendered** for CPU-only nodes — it is only appended to
the drawer tabset when `node$has_gpu == TRUE`.

This is determined by Slurm `Gres` (the authority on whether GPUs are
expected), not by the presence of `nvidia-smi` on the node. `nvidia-smi` is
installed on CPU nodes (common image) and fails with "couldn't communicate
with the NVIDIA driver" — treating that as a fault would raise ~150 false
alarms.

### GPU status values

| Status | Meaning |
|---|---|
| `ok` | GPUs present, `nvidia-smi` succeeded |
| `not_applicable` | CPU node — no GPUs expected |
| `not_collected` | Node unreachable or powered off |
| `nvidia_smi_failed` | Slurm advertises GPUs but `nvidia-smi` returned no data (driver may be down) |

> Missing telemetry is `null` + status, never `0`. A CPU node's GPU
> utilization renders "CPU NODE", never "0%".

## Related documentation

- [Node Viewer](node-viewer.md) — GPU details in the node drawer
- [Slurm](slurm.md) — GRES/GPU allocation parsing
- [Collectors](collectors.md) — SSH probe and nvidia-smi collection
- [Data Flow](data-flow.md) — GPU telemetry in the collection sequence

## Infographic

![GPU Monitoring](infographics/gpu-monitoring.svg)

## GPU data collection sequence

```mermaid
sequenceDiagram
    participant M as Merge Engine
    participant S as SSH Collector
    participant N as Compute Node (GPU)
    participant C as Cache

    M->>M: Check Slurm GRES for GPU expectation
    alt GRES indicates GPUs
        M->>S: Include node in SSH target set
        S->>N: ssh (single session, base64 probe)
        N->>N: nvidia-smi --query-gpu=...
        N-->>S: Per-GPU metrics (16 fields)
        S->>C: Write to collection/ssh/<node>.json
    else No GPUs (CPU node)
        M->>C: gpu.status = "not_applicable"
        Note over C: Renders "CPU NODE" in UI<br/>GPU absence is NOT an error
    end
    M->>C: Merge GPU data into node record
```
