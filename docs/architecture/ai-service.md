# Mr. Kelvin AI service container (CT 140)

Status: architecture amendment, 2026-11-05. **NOT IMPLEMENTED OR VERIFIED** —
no AI image, GPU passthrough, inference runtime, or container lifecycle exists
yet. The allocation planner emits intent only; dispatch, host operations and
physical installation require separate explicit authorization.

Mr. Kelvin AI is deployed as an isolated, Proxmox-managed unprivileged LXC
container. It never runs directly on the Proxmox host and a dedicated KVM
virtual machine is not the default deployment mechanism. COPS OS consists of
six isolated LXC service roles; CT 140 is the mandatory deployment mechanism
whenever local Mr. Kelvin AI is enabled and its hardware compatibility
requirements are satisfied. The appliance remains fully operational when AI is
disabled or unavailable.

## Service allocation

| Container | Service              | Default placement    |
| --------- | -------------------- | -------------------- |
| CT 100    | COPS Core            | `cops-mgm2` (test)   |
| CT 110    | Database             | `cops-mgm2` (test)   |
| CT 120    | Telemetry            | `cops-mgm2` (test)   |
| CT 130    | Workers              | `cops-mgm2` (test)   |
| CT 140    | Mr. Kelvin AI        | `cops-mgm1` (target) |
| CT 150    | Gateway              | `cops-mgm2` (test)   |

During offline ISO validation all mandatory containers must be deployable on a
single test host. CT 140 must also be deployable there when suitable AI
hardware and dependencies exist; the installer must allow AI to be disabled
when they do not.

The container ID is configurable (`ai.ctid` in the planner configuration) to
avoid collisions with existing Proxmox resources. An explicit CTID is honored
exactly — the planner fails on collision rather than silently relocating a
GPU-bound container.

## Responsibilities

CT 140 provides: the Mr. Kelvin inference runtime; an OpenAI-compatible
inference API where supported; fast-mode model execution; model configuration
and routing; GPU resource management; AI health monitoring; authorized COPS
context retrieval; inference request logging with sensitive-data protection;
and model lifecycle management. AI runtime dependencies stay separate from
COPS Core.

## GPU support

The intended GPU-capable host is `cops-mgm1` (two Tesla P100). Deployment must
detect actual GPU hardware, PCI devices, drivers, device nodes, memory
capacity and compute capability before enabling AI.

- The NVIDIA kernel driver stays on the Proxmox host; compatible NVIDIA
  userspace libraries run inside CT 140.
- Only explicitly approved GPU device nodes are exposed (control nodes
  `/dev/nvidiactl`, `/dev/nvidia-uvm`, `/dev/nvidia-uvm-tools`,
  `/dev/nvidia-modeset` plus enumerated `/dev/nvidiaN` compute devices).
- The container stays unprivileged; device access uses cgroup device rules,
  not privileged mode. Privileged LXC requires a documented compatibility
  requirement, explicit approval, and unrestricted host device access is never
  granted.
- Compatibility must be tested against the selected Proxmox kernel, NVIDIA
  driver, container userspace and inference framework. Legacy GPUs such as
  Tesla P100 get special attention: the latest CUDA or inference runtime must
  not be assumed to support the available hardware.
- If GPU access is unsupported, the limitation is reported; container
  isolation is never silently weakened.

## Storage

AI runtime and models are separated:

```text
CT 140 — Mr. Kelvin AI
├── Container rootfs                 (replaceable)
├── Inference runtime
├── Model configuration
├── API service
├── Health endpoints
└── Persistent mounts (Proxmox-managed volumes)
    ├── /var/lib/cops-ai/models
    ├── /var/lib/cops-ai/cache
    └── /var/lib/cops-ai/index
```

Model weights must survive container replacement and runtime upgrades. Model
caches and temporary files get configurable capacity limits. AI weights are
not included in the base ISO; a separately versioned offline AI model bundle
is used when required.

## Networking

CT 140 joins a restricted internal service network (backend bridge only — it
is not on the application bridge and has no public listener). Only approved
COPS services may reach the inference API. Enforced: internal API
authentication, request authorization, network restrictions, timeouts,
concurrency limits, rate limits where appropriate, structured error reporting,
and TLS when traffic crosses trust boundaries.

Mr. Kelvin receives only data permitted by the requesting user's COPS RBAC
permissions. CT 140 gets no unrestricted database access — authorized COPS
APIs provide inventory, monitoring and incident context.

## Runtime selection

Fast inference mode is the default (`local-fast`: GPU-backed local runtime,
OpenAI-compatible endpoint). CPU-only fallback (`cpu`) is supported only when
explicitly enabled and performance is acceptable. `remote` mode routes to an
administrator-configured compatible remote provider. The concrete model is
chosen only after assessing GPU architecture, VRAM, host RAM, supported
inference backends, context length, model license, quantization compatibility
and measured inference performance — a ~4B compact model is preferred for
low-latency infrastructure Q&A but is not assumed acceptable without testing.
If CT 140 is unavailable, COPS Core continues to function normally; the app
provider contract already degrades to a structured refusal
(`R/ai_provider.R`: disabled / local / remote / external).

## Lifecycle

The appliance orchestrator must support AI container creation, GPU capability
validation, model-volume attachment, inference runtime initialization, API
health validation, start/stop/restart, resource configuration, runtime
upgrades, model updates, logs/diagnostics, and container replacement while
retaining persistent models. For unsupported hardware the wizard presents AI
as unavailable or disabled without blocking core installation. AI lifecycle is
a post-firstboot managed-service concern — it is not a firstboot READY gate,
so AI failure can never block appliance readiness.

## Cluster placement

Production AI placement is `cops-mgm1`. Installation testing on `cops-mgm2`
validates container creation without assuming GPU availability. For clustered
deployments, eligible AI hosts are defined by discovered GPU capability; a
GPU-dependent container is never automatically relocated to a host lacking
compatible GPUs, device mapping is verified after any relocation, AI
availability stays independent of COPS Core HA, and no AI failover is
advertised without tested compatible alternate hosts. A GPU-bound LXC may not
support the same live-migration behavior as a CPU-only container; any required
stop-and-restart recovery procedure is documented.

## Unified UI integration

The appliance service-management interface displays: container status, host
placement, GPU model, GPU utilization, GPU memory utilization, selected AI
model, inference backend, request latency, active requests, storage
utilization, API health and recent errors. Authorized controls: restart AI,
change model, configure inference limits, view logs, update inference
runtime, enable/disable AI. No arbitrary GPU or host commands are exposed
through the frontend.

## Required tests

1. CT 140 creation.
2. Unprivileged-container isolation.
3. Correct device mapping.
4. GPU visibility inside LXC.
5. Model loading.
6. Inference API functionality.
7. COPS Core to AI communication.
8. RBAC enforcement.
9. AI container restart.
10. AI model persistence after container replacement.
11. AI-disabled installation.
12. COPS availability during AI failure.
13. Runtime compatibility with actual GPU hardware.

## Acceptance criteria

Mr. Kelvin AI operates as an independently managed LXC service. The Proxmox
host provides kernel-level GPU support without hosting the inference process
directly. COPS Core interacts with AI through a documented, authenticated
internal API. Model files reside on independently managed persistent storage.
The AI container is replaceable and upgradeable without affecting COPS Core or
the database. The appliance remains fully operational when AI is disabled or
unavailable.

## Current implementation boundary

`cops-os/containers/plan.py` implements the allocation contract: `ai` accepts
`true`/`false` or `{enabled, ctid, mode, gpu}`; enabled AI plans an
unprivileged CT (default preferred ID 140, 4 cores / 8192 MiB / 16 GiB
rootfs), mounts `/var/lib/cops-ai/{models,cache,index}` (64 GiB default
persistent volume), emits the GPU passthrough intent (host-kernel driver,
container userspace, approved device nodes only, `privileged: false`),
restricts networking to the backend bridge with `ai_clients: ["core"]`, and
marks the inference API OpenAI-compatible with `context_source: core-api` and
no public listener. `mode` is `local-fast` (GPU required), `cpu` (GPU not
required — the only CPU fallback) or `remote` (administrator-configured
provider). Explicit `ctid` values are honored exactly and fail on collision.

Still unimplemented: image contents, GPU device enumeration/validation on a
real host, LXC creation, model bundle, inference runtime, health probes,
firewall rules, UI service panel, and all physical evidence. Planner output
remains `allocation-intent` with `deployed: false`.
