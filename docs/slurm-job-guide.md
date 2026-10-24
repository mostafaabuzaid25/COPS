# Running Jobs on the Cluster — srun & sbatch Guide

This guide explains how to run work **on the compute nodes** through
Slurm instead of running it directly on the shared login nodes
(hpc5–hpc7). Login nodes are for editing, compiling, file transfers,
and short interactive tasks — sustained compute, AI workloads, and
long-running processes must go through Slurm.

## Interactive jobs — `srun`

Use `srun` when you need a live shell on a compute node — debugging,
exploring data, building and testing code, or running an agent/REPL
interactively.

```bash
# General interactive shell on a CPU node
srun --pty --time=01:00:00 --cpus-per-task=4 --mem=8G bash

# High-memory work → the smp (shared-memory) partition
srun --pty --partition=smp --time=04:00:00 --mem=128G bash

# GPU/AI work → a GPU partition on the GPU cluster
srun --pty --partition=gpu --gres=gpu:1 --time=02:00:00 bash
```

Notes:

- `--time` is HH:MM:SS. Keep interactive sessions short; release the
  node with `exit` when done.
- `--gres=gpu:N` requests N GPUs — required for AI/inference work.
- An `srun` shell runs **on the compute node** — `hostname` confirms
  you left the login tier.

## Batch jobs — `sbatch`

Use `sbatch` for anything longer than a quick test — training runs,
inference serving, data pipelines, overnight jobs. Write a job script
and submit it:

```bash
#!/bin/bash
#SBATCH --job-name=my-job
#SBATCH --partition=main            # pick by workload type — table below
#SBATCH --time=08:00:00
#SBATCH --nodes=1
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --gres=gpu:1                # only for GPU jobs
#SBATCH --output=%x-%j.out          # stdout/stderr log file

module load cuda/python 2>/dev/null || true
python train.py --config cfg.yaml
```

```bash
sbatch my-job.slurm        # submit
squeue -u $USER            # watch it
scancel <jobid>            # cancel it
```

## Choosing the right partition

| Workload type | Partition | Cluster | Example |
|---|---|---|---|
| High-memory (large datasets, assembly, big R/Python) | `smp` | Markov03 | `--partition=smp --mem=128G` |
| AI agent / LLM inference / training | `gpu` | Pioneer | `--partition=gpu --gres=gpu:1` |
| AI tooling that is CPU-only | `cpu`/`main` | Markov03 | `--partition=cpu --cpus-per-task=8` |
| General compute | `main`/`compute` | Markov03 | `--partition=main` |
| Data transfer / staging | `dtn` | Markov03 | `--partition=dtn` |

Check live partition names and availability in **COPS → Clusters** or
with `sinfo -Nel` on a login node — partition names differ between
clusters (`sinfo` lists them with node states).

## Why this matters

Processes found running compute work on the login nodes are flagged
by the resource-usage policy and may be terminated; repeated incidents
deduct reputation credit. Running the same work through `srun`/`sbatch`
puts it on hardware reserved for compute, under fair-share scheduling —
and keeps your account in good standing.

## Official documentation

Full cluster documentation, partition details, and account policies:
**https://sites.google.com/a/case.edu/hpcc/** (HPC Home — Research
Computing & Cyberinfrastructure, Case Western Reserve University).

Questions or allocation requests: contact RCCI Research Computing
Operations.
