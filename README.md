# k8s-http2-lb

This demo shows the load-balancing behavior differences between HTTP/1.1 and HTTP/2 in a Kubernetes ClusterIP (L4) environment.

Korean version: `README.ko.md`

## Prerequisites

- Docker
- kubectl + Kubernetes cluster (e.g. Docker Desktop, kind, minikube)

## Quick Start

```bash
# Single-client test
./run.sh run

# Multi-client test (parallelism from manifest-multi.yaml)
./run.sh multi
```

## Structure

```
├── server/          # h2c-enabled backend server (Go)
├── client/          # HTTP/1.1 vs HTTP/2 comparison client (Go)
├── manifest.yaml    # Backend Deployment + ClusterIP Service + Single Client Job
├── manifest-multi.yaml  # Multi-client Job (completions/parallelism configurable)
└── run.sh           # Build, deploy, test, and cleanup automation
```

## Commands

| Command | Description |
|---|---|
| `run` / `single` | Run one client pod that sends HTTP/1.1 and HTTP/2 requests |
| `multi` | Run multiple client pods in parallel (per `manifest-multi.yaml`) |
| `cleanup` | Delete test resources from the cluster |

## Fairness Metrics

The result output includes fairness metrics per protocol section:

- **Jain's Fairness Index (primary)**
  - Formula: `J = (sum(x_i)^2) / (n * sum(x_i^2))`
  - Range: `0 < J <= 1`
  - Interpretation: closer to `1.0` means more even distribution across backend pods.
- **CV: Coefficient of Variation (secondary)**
  - Formula: `CV = stddev(x_i) / mean(x_i)`
  - Range: `CV >= 0`
  - Interpretation: closer to `0.0` means more even distribution.

Where `x_i` is the request count handled by pod `i`, and `n` is the number of backend pods.

### Practical Interpretation Guide

- `Jain >= 0.90` and `CV <= 0.20`: generally well-balanced.
- `Jain 0.70-0.90` and `CV 0.20-0.60`: moderate skew.
- `Jain < 0.70` or `CV > 0.60`: clear concentration/skew.

Use Jain's index as the headline metric, and CV as a support metric for magnitude of variation.

### Notes and Caveats

- Sample size matters: use enough requests to reduce random noise.
- Pod count matters: expected distribution changes when backend replica count changes.
- Connection-level effects matter: keep-alive and HTTP/2 multiplexing can cause concentration even with many requests.

