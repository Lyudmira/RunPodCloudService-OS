# RunPodCloudService-OS

**RunPod** workflow scripts for AI research workloads — used by the
[OmniScene](https://github.com/Lyudmira/OmniScene) project as its recommended
cloud compute backend.

> **Disclaimer**: This project has no affiliation with RunPod Inc. and has
> received no sponsorship or compensation from them. Recommending RunPod
> reflects our own engineering evaluation of the cost/workflow trade-offs for
> GPU-accelerated research. Nothing here constitutes official RunPod guidance
> or support. Use at your own risk.

---

## Why RunPod for OmniScene

OmniScene's training pipeline (FastGS CUDA extensions + MoGe depth estimation
+ RAP point-flow) has three requirements that shaped this choice:

| Requirement | Why RunPod fits |
|---|---|
| **Cheap GPU-idle time** | Attach a Network Volume to a CPU-only pod while editing code; switch to GPU pod only for training runs. GPU billing stops the moment you terminate the GPU pod. |
| **Low egress cost** | RunPod Network Volumes live in the same datacenter as the pods. `pack.sh` pushes to GHCR once at end-of-day; `onstart.sh` pulls once on a fresh volume. No per-GB bandwidth fee between pod and volume. |
| **Persistent workspace** | The Network Volume survives pod termination. Conda envs, checkpoints, and code stay in place across CPU↔GPU pod switches without re-downloading. |

vast.ai is cheaper per GPU-hour in theory, but its per-GB bandwidth pricing
makes the GHCR snapshot workflow significantly more expensive in practice, and
it has no equivalent of RunPod's CPU/GPU pod-switch pattern.

---

## Scripts

| File | Purpose |
|---|---|
| `pack.sh` | End-of-day: split `/workspace` into multiple GHCR snapshot tags and push via ORAS |
| `onstart.sh` | Pod start: restore split GHCR snapshots selectively onto a fresh Network Volume |
| `.env.template` | Credential and configuration template — copy to `.env`, never commit |

### Snapshot layout

`pack.sh` pushes one OCI artifact per logical group for a given `AI_ENV_TAG`:

```
<tag>-base                   core workspace (no conda envs / runs / weights)
<tag>-conda-<env>            one package per conda environment directory
<tag>-run-<root>-<name>      one package per run/output/wandb subdirectory
<tag>-weights-<group>        one package per checkpoint group
<tag>-weights-root           loose root-level weight files (if any)
<tag>-manifest               JSON index of everything pushed for this tag
```

`onstart.sh` reads the manifest and pulls only what the restore profile asks for:

```
RESTORE_BASE=1           # always recommended
RESTORE_CONDA_ENVS=1     # pull conda envs (can filter by tag)
RESTORE_RUNS=0           # skip run artefacts by default
RESTORE_WEIGHTS=0        # skip checkpoints by default
```

Fine-grained filters:

```bash
RESTORE_CONDA_TAGS="conda-omniscene"
RESTORE_RUN_TAGS="run-outputs-exp1"
RESTORE_WEIGHT_TAGS="weights-checkpoints-exp1"
```

---

## Quick start

### 1. Configure credentials

```bash
cp .env.template .env
$EDITOR .env      # fill in GITHUB_USER, GITHUB_TOKEN, and R2 keys
```

### 2. Pack at end of day (run inside the RunPod pod)

```bash
bash pack.sh [--tag 2026-04-05]
```

### 3. Restore on a fresh pod

Paste `onstart.sh` into RunPod's **"Container Start Command"** field, or run
manually after attaching a fresh Network Volume:

```bash
bash onstart.sh
```

Set `GITHUB_USER`, `GITHUB_TOKEN`, and optionally `GHCR_AI_REPO` in the pod's
**Environment Variables** tab (or place them in `/root/.env` on the image).

---

## Requirements

- `micromamba` or `conda` for environment management (inside the pod image)
- `oras` and `zstd` — auto-installed by the scripts if absent
- A GitHub Personal Access Token with `write:packages` + `read:packages` scopes
- Optional: Cloudflare R2 bucket for checkpoint/dataset sync

---

## Relationship to OmniScene

This repo lives at `deps/RunPodCloudService-OS/` inside OmniScene and is
referenced as a git submodule. OmniScene's `README.md` points here for cloud
setup instructions. The scripts are self-contained and can be used independently
of OmniScene for any RunPod + GHCR workspace workflow.
