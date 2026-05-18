# LLM Inference Stack — SRE & DevOps Runbook

**Stack:** vLLM (ROCm/MI300X) · NGINX · OpenWebUI · Prometheus · Grafana · node-exporter · cAdvisor  
**Model:** Qwen/Qwen2.5-32B-Instruct (61 GiB, bfloat16)  
**Last updated:** 2026-05-18  
**Author:** SRE / Platform Engineering

---

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [Prerequisites](#2-prerequisites)
3. [Step 1 — Repository & Environment Setup](#3-step-1--repository--environment-setup)
4. [Step 2 — TLS Certificate Generation](#4-step-2--tls-certificate-generation)
5. [Step 3 — Bring the Stack Up](#5-step-3--bring-the-stack-up)
6. [Step 4 — Wait for vLLM to Be Ready](#6-step-4--wait-for-vllm-to-be-ready)
7. [Step 5 — Smoke Tests & Verification](#7-step-5--smoke-tests--verification)
8. [Step 6 — SRE Test Suite](#8-step-6--sre-test-suite)
9. [Step 7 — Observability Validation](#9-step-7--observability-validation)
10. [Step 8 — Load Testing](#10-step-8--load-testing)
11. [Step 9 — Chaos & Resilience Testing](#11-step-9--chaos--resilience-testing)
12. [Operational Runbook — Day 2](#12-operational-runbook--day-2)
13. [SLO Reference](#13-slo-reference)
14. [Challenges Faced](#14-challenges-faced)

---

## 1. Architecture Overview

```
Internet / Client
       │
       ▼
  ┌─────────┐  :8080 (HTTP→HTTPS redirect)
  │  NGINX  │  :8443 (HTTPS, TLS termination)
  │ Gateway │  Rate limit: 10 req/s, burst=20
  └────┬────┘
       │  internal Docker network (backend)
       ▼
  ┌─────────┐  :8000 (internal only, never exposed)
  │  vLLM   │  ROCm, MI300X, bfloat16
  │ OpenAI  │  Qwen2.5-32B-Instruct
  │  API    │  max_model_len=32768
  └────┬────┘
       │
  ┌────┴──────────────────────────────────┐
  │              backend network          │
  │                                       │
  ▼                    ▼                  ▼
┌──────────┐    ┌────────────┐    ┌────────────┐
│OpenWebUI │    │ Prometheus │    │  Grafana   │
│  :8088   │    │   :9090    │    │   :3000    │
└──────────┘    └─────┬──────┘    └────────────┘
                      │ scrapes
          ┌───────────┼───────────┐
          ▼           ▼           ▼
     vllm:8000  node-exp:9100  cadvisor:8080
```

**Key design decisions:**
- vLLM port 8000 is `expose`d (container-to-container only), never `ports`-mapped to the host. All external traffic must go through NGINX.
- NGINX enforces rate limiting and TLS termination. It also blocks `/metrics` from external access.
- Prometheus scrapes vLLM, node-exporter, and cAdvisor every 15 seconds over the internal network.
- All services use `restart: unless-stopped` for automatic recovery after host reboots or crashes.
- The HuggingFace model cache is stored in a named Docker volume (`hf_cache`) so the 61 GiB model is not re-downloaded on container restarts.

---

## 2. Prerequisites

Verify each item before proceeding. Missing prerequisites are the most common cause of deployment failure.

### 2.1 System requirements

| Requirement | Check command | Expected |
|---|---|---|
| Docker ≥ 24 | `docker --version` | `Docker version 24+` |
| Docker Compose v2 | `docker compose version` | `v2.x.x` |
| AMD GPU (MI300X) | `rocm-smi` | GPU listed, no errors |
| `/dev/kfd` present | `ls /dev/kfd` | File exists |
| `/dev/dri` present | `ls /dev/dri` | `card*`, `renderD*` entries |
| ROCm drivers | `rocm-smi --showmeminfo vram` | VRAM reported |
| Internet access | `curl -I https://huggingface.co` | HTTP 200 |

```bash
# Quick prerequisite check — run all at once
docker --version && docker compose version
ls /dev/kfd /dev/dri
rocm-smi
```

### 2.2 HuggingFace access

The model `Qwen/Qwen2.5-32B-Instruct` requires a HuggingFace account with access granted.

1. Create an account at https://huggingface.co
2. Request access to `Qwen/Qwen2.5-32B-Instruct` at https://huggingface.co/Qwen/Qwen2.5-32B-Instruct
3. Generate a token at https://huggingface.co/settings/tokens (read scope is sufficient)

### 2.3 Disk space

| Item | Size |
|---|---|
| Docker images (all 7) | ~10 GB |
| Model weights (hf_cache volume) | ~61 GB |
| Prometheus TSDB (15-day retention) | ~2–5 GB |
| **Total** | **~75 GB** |

---

## 3. Step 1 — Repository & Environment Setup

```bash
# Clone or navigate to the project
cd /root/vllm/llm-inference-stack

# Copy the example env file
cp .env.example .env
```

Edit `.env` and fill in both values:

```bash
# .env
HF_TOKEN=hf_your_actual_token_here
GRAFANA_ADMIN_PASSWORD=choose_a_strong_password
```

> Never commit `.env` to version control. It is already in `.gitignore`.

Verify the file is correct before continuing:

```bash
grep -E "^HF_TOKEN=hf_|^GRAFANA_ADMIN_PASSWORD=.+" .env | wc -l
# Should print: 2
```

---

## 4. Step 2 — TLS Certificate Generation

NGINX terminates TLS on port 8443. A self-signed certificate is used for local/internal deployments.

```bash
bash nginx/gen-certs.sh
```

Expected output:
```
Certificates written to /root/vllm/llm-inference-stack/nginx/certs
```

Verify:
```bash
ls -la nginx/certs/
# nginx.crt  (world-readable)
# nginx.key  (mode 600, root-only)

openssl x509 -in nginx/certs/nginx.crt -noout -subject -dates
# subject=CN=localhost, O=LLM Inference Stack
# notAfter=<825 days from now>
```

> The `nginx/certs/` directory is git-ignored. Re-run `gen-certs.sh` on every new deployment host.

**Optional — trust the cert in your browser:**

```bash
# Linux (system-wide)
sudo cp nginx/certs/nginx.crt /usr/local/share/ca-certificates/llm-stack.crt
sudo update-ca-certificates
```

---

## 5. Step 3 — Bring the Stack Up

```bash
docker compose up -d
```

This command:
1. Pulls all 7 images (first run: ~10 GB download)
2. Creates the `backend` Docker network
3. Creates named volumes: `hf_cache`, `grafana_data`, `prometheus_data`
4. Starts all containers in dependency order

Expected output (first run):
```
✔ Network llm-inference-stack_backend  Created
✔ Volume "llm-inference-stack_hf_cache"  Created
✔ Container prometheus  Started
✔ Container node-exporter  Started
✔ Container cadvisor  Started
✔ Container grafana  Started
✔ Container vllm  Started
✔ Container nginx  Started
✔ Container openwebui  Started
```

> The warning `the attribute 'version' is obsolete` is cosmetic — Docker Compose v2 no longer requires the `version:` field. It has no functional impact.

Check that all 7 containers are running:

```bash
docker compose ps
```

Expected: all containers in `Up` state. `vllm`, `openwebui`, and `cadvisor` will show `health: starting` for the first few minutes — this is normal.

---

## 6. Step 4 — Wait for vLLM to Be Ready

vLLM takes **3–6 minutes** on first start to:
1. Download model weights from HuggingFace (~38s if cached, longer on first run)
2. Load 61 GiB of weights into GPU VRAM (~22s)
3. Run `torch.compile` (Dynamo + Inductor) (~20s)
4. Warm up and capture CUDA graphs (~6s)

Monitor progress:

```bash
docker logs vllm --follow
```

The stack is ready when you see:
```
INFO:     Application startup complete.
INFO:     Uvicorn running on http://0.0.0.0:8000 (Press CTRL+C to quit)
```

**Key milestones to watch for in the logs:**

| Log message | Meaning |
|---|---|
| `Starting to load model weights` | Weights loading from cache/HF |
| `Loading safetensors checkpoint shards` | Shards being loaded into GPU |
| `torch.compile` | JIT compilation (one-time, ~20s) |
| `KV cache: X GiB available` | GPU memory allocated for inference |
| `Application startup complete` | ✅ Ready to serve requests |

Check vLLM health directly:
```bash
docker exec nginx curl -s http://vllm:8000/health
# Expected: {"status":"ok"}
```

---

## 7. Step 5 — Smoke Tests & Verification

Run these in order after vLLM reports ready.

### 7.1 Container health

```bash
docker compose ps
```

All 7 containers should be `Up`. vLLM, openwebui, and cadvisor should show `(healthy)`.

### 7.2 API via NGINX (HTTP)

```bash
curl http://localhost:8080/v1/models
```

Expected:
```json
{"object":"list","data":[{"id":"Qwen/Qwen2.5-32B-Instruct","object":"model","max_model_len":32768}]}
```

### 7.3 API via NGINX (HTTPS)

```bash
curl -k https://localhost:8443/v1/models
# -k skips cert verification for self-signed certs
```

### 7.4 HTTP → HTTPS redirect

```bash
curl -v http://localhost:8080/v1/models 2>&1 | grep "< HTTP\|Location:"
# Expected: HTTP/1.1 301 and Location: https://...
```

### 7.5 Inference test

```bash
curl http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dummy" \
  -d '{
    "model": "Qwen/Qwen2.5-32B-Instruct",
    "messages": [{"role": "user", "content": "Hello! Reply in one sentence."}],
    "max_tokens": 50
  }'
```

Expected: JSON response with `choices[0].message.content` populated.

### 7.6 Security: metrics endpoint blocked

```bash
curl -o /dev/null -w "%{http_code}" http://localhost:8080/metrics
# Expected: 403
```

### 7.7 Security: vLLM not directly reachable

```bash
curl --max-time 3 http://localhost:8000/health
# Expected: connection refused (port not exposed to host)
```

### 7.8 Prometheus targets

```bash
curl -s http://localhost:9090/api/v1/targets | python3 -m json.tool | grep -E '"job"|"health"'
```

All three jobs (`vllm`, `node-exporter`, `cadvisor`) should show `"health": "up"`.

### 7.9 Grafana

Navigate to http://localhost:3000, log in with `admin` / `<GRAFANA_ADMIN_PASSWORD>`.  
The **vLLM Inference Stack** dashboard is pre-provisioned under Dashboards → Browse.

### 7.10 OpenWebUI

Navigate to http://localhost:8088. Create an account (local, no external auth required).  
The model `Qwen/Qwen2.5-32B-Instruct` should appear in the model selector.

---

## 8. Step 6 — SRE Test Suite

The core SRE test suite validates availability, latency SLOs, rate limiting, security, and container health.

```bash
bash tests/sre_test_suite.sh
```

**What it tests:**

| Section | Checks |
|---|---|
| Availability | NGINX health, models endpoint, Prometheus, Grafana all return 200 |
| Latency SLOs | Health check < 200ms, models list < 500ms, Prometheus < 1000ms |
| Rate limiting | 25 rapid requests — at least 1 must return 429 |
| Security | `/metrics` returns 403; port 8000 not reachable from host |
| Container health | All 6 containers running, none unhealthy |

Expected output:
```
[1/5] AVAILABILITY
✔ NGINX health endpoint (HTTP 200)
✔ Models list endpoint (HTTP 200)
✔ Prometheus UI (HTTP 200)
✔ Grafana UI (HTTP 200)
✔ Model registered in API

[2/5] LATENCY SLOs
✔ Health check p99 < 200ms (12ms ≤ 200ms)
✔ Models list < 500ms (8ms ≤ 500ms)
✔ Prometheus query < 1000ms (45ms ≤ 1000ms)

[3/5] RATE LIMITING (NGINX 10 req/s, burst=20)
  Sending 25 rapid requests...
  Results: 20 OK, 5 rate-limited
✔ Rate limiting is active (5/25 requests throttled)

[4/5] SECURITY
✔ Metrics endpoint blocked externally (403)
✔ vLLM port 8000 not exposed to host

[5/5] CONTAINER HEALTH
✔ vllm: running (health: healthy)
✔ nginx: running (health: n/a)
...

━━━ RESULTS ━━━
  PASS: 14  FAIL: 0  WARN: 0
All critical checks passed.
```

---

## 9. Step 7 — Observability Validation

```bash
bash tests/observability_test.sh
```

**What it tests:**

| Section | Checks |
|---|---|
| Prometheus targets | `vllm`, `node-exporter`, `cadvisor` all `up` |
| vLLM metrics | 5 key metrics present: active requests, KV cache %, latency, prompt tokens, generation tokens |
| Infrastructure metrics | `node_cpu_seconds_total`, `node_memory_MemAvailable_bytes`, `container_cpu_usage_seconds_total` |
| Grafana datasource | Prometheus datasource returns `status: success`; vLLM dashboard provisioned |

All 11 checks should pass. If a vLLM metric is missing, it means no inference requests have been made yet — send a test request first.

---

## 10. Step 8 — Load Testing

The load test validates throughput and latency SLOs under sustained traffic.

```bash
python3 tests/load_test.py
# Default: 3 req/s for 30s, 10 concurrent workers
```

Custom parameters:
```bash
python3 tests/load_test.py --rps 5 --duration 60 --workers 20
```

**SLO targets:**

| SLO | Target |
|---|---|
| p95 inference latency | ≤ 30,000ms (30s) |
| Error rate (non-429) | < 1% |
| Throughput | ≥ 2 req/s |

Expected output:
```
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  LOAD TEST RESULTS  (90 requests over 30s)
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  Throughput : 3.00 req/s
  HTTP 200   :   72  (80.0%)
  HTTP 429   :   18  (20.0%)  ← rate limited
  Errors     :    0  (0.0%)

  Latency (successful requests):
    p50  :   4200 ms
    p95  :  18500 ms
    p99  :  24000 ms
    max  :  28000 ms

  SLO Evaluation:
  ✔ p95 latency 18500ms ≤ 30000ms
  ✔ Error rate 0.00% ≤ 1.0%
  ✔ Throughput 3.00 req/s ≥ 2.0 req/s

  ✔ ALL SLOs MET
```

> 429 responses are expected and correct — they indicate rate limiting is working. They are excluded from the error rate calculation.

---

## 11. Step 9 — Chaos & Resilience Testing

```bash
bash tests/chaos_test.sh
```

**What it tests:**

| Test | Action | Pass condition |
|---|---|---|
| NGINX restart recovery | `docker restart nginx` | API responds within 30s |
| Prometheus restart recovery | `docker restart prometheus` | Prometheus healthy within 30s |
| Restart policy | Inspect all containers | All have `unless-stopped` policy |

> **Note:** The chaos test does NOT restart vLLM — a vLLM restart takes 3–6 minutes to reload the model. This is a known operational constraint, not a bug.

Expected output:
```
[PRE-FLIGHT] Baseline health check
✔ Baseline API healthy

[1/3] NGINX RESTART RECOVERY
  Restarting nginx container...
  Waiting for nginx to recover... (5s)
✔ API recovered after NGINX restart

[2/3] PROMETHEUS RESTART RECOVERY
  Restarting prometheus container...
  Waiting for prometheus to recover... (6s)
✔ Prometheus recovered and healthy

[3/3] RESTART POLICY VALIDATION
✔ vllm restart policy: unless-stopped
✔ nginx restart policy: unless-stopped
✔ prometheus restart policy: unless-stopped
✔ grafana restart policy: unless-stopped

━━━ CHAOS TEST RESULTS ━━━
  PASS: 7  FAIL: 0
All resilience checks passed.
```

---

## 12. Operational Runbook — Day 2

### Restart the stack

```bash
docker compose restart
# Or restart a single service:
docker compose restart nginx
```

### Stop and start without losing data

```bash
docker compose down        # stops and removes containers, keeps volumes
docker compose up -d       # recreates containers, volumes intact
```

> `docker compose down -v` removes volumes including the model cache. Avoid unless intentional.

### Update a service image

```bash
docker compose pull nginx          # pull latest image
docker compose up -d nginx         # recreate only nginx
```

### View logs

```bash
docker logs vllm --follow --tail 100
docker logs nginx --follow
docker compose logs --follow        # all services
```

### Check GPU utilization

```bash
rocm-smi
# Or watch continuously:
watch -n 2 rocm-smi
```

### Check KV cache usage (via Prometheus)

```bash
curl -s "http://localhost:9090/api/v1/query?query=vllm:kv_cache_usage_perc" \
  | python3 -m json.tool
```

### Rotate TLS certificate

```bash
bash nginx/gen-certs.sh
docker compose restart nginx
```

### Backup Grafana dashboards

```bash
docker run --rm -v llm-inference-stack_grafana_data:/data \
  alpine tar czf - /data > grafana_backup_$(date +%Y%m%d).tar.gz
```

### Common failure modes

| Symptom | Likely cause | Fix |
|---|---|---|
| `vllm` stuck in `health: starting` | Model still loading | Wait 3–6 min, check `docker logs vllm` |
| `curl: (7) Failed to connect` on port 8080 | NGINX not started | `docker compose restart nginx` |
| `403` on `/v1/` | NGINX config issue | Check `docker logs nginx` |
| `502 Bad Gateway` | vLLM not ready or crashed | Check `docker logs vllm` |
| `429 Too Many Requests` | Rate limit hit | Normal; back off and retry |
| Grafana shows no data | Prometheus not scraping | Check `http://localhost:9090/targets` |
| `HF_TOKEN` error in vLLM logs | Invalid or missing token | Update `.env`, `docker compose up -d vllm` |
| Out of GPU memory | Model too large for VRAM | Reduce `--gpu-memory-utilization` in `docker-compose.yml` |

---

## 13. SLO Reference

| SLO | Target | Measured by |
|---|---|---|
| API availability | 100% containers running | `sre_test_suite.sh` |
| p95 inference latency | ≤ 30s | `load_test.py` |
| Error rate (non-429) | < 1% | `load_test.py` |
| Metrics coverage | 5 vLLM metrics scraped | `observability_test.sh` |
| NGINX recovery time | < 30s | `chaos_test.sh` |
| Prometheus recovery time | < 30s | `chaos_test.sh` |

---

## 14. Challenges Faced

This section documents real engineering challenges encountered during the design and deployment of this stack, and how they were resolved.

---

### Challenge 1 — vLLM port isolation

**Problem:** By default, developers expose vLLM's port 8000 directly to the host for convenience. This bypasses all rate limiting and security controls, and exposes raw inference capacity to anyone on the network.

**Solution:** Used Docker's `expose` directive (container-to-container only) instead of `ports` for vLLM. All external traffic is forced through NGINX, which enforces rate limiting (10 req/s, burst=20) and TLS. The chaos test and SRE suite both verify that port 8000 is unreachable from the host.

**Lesson:** Never expose GPU inference endpoints directly. The cost of a single unthrottled client saturating the GPU is high — it blocks all other users and can cause OOM crashes.

---

### Challenge 2 — LLM inference timeouts in NGINX

**Problem:** Default NGINX proxy timeouts (60s) are far too short for LLM inference. A 32B model generating 500 tokens can take 30–90 seconds. With default settings, NGINX returns `504 Gateway Timeout` mid-response, which is especially damaging for streaming completions.

**Solution:** Set `proxy_read_timeout 300s` and `proxy_send_timeout 300s` in `nginx.conf`. Also disabled `proxy_buffering` and `proxy_cache` for the `/v1/` location to support streaming (chunked transfer encoding). The SLO for p95 latency is set at 30s, which is realistic for short prompts on MI300X.

**Lesson:** LLM proxies need timeout and buffering configuration that is completely different from typical web API proxies.

---

### Challenge 3 — ROCm-specific vLLM warnings

**Problem:** vLLM on ROCm emits several warnings that look alarming but are non-fatal:
- `TURBOQUANT backend incompatible with AttentionType.DECODER, overriding with ROCM_ATTN` — ROCm uses its own attention backend; TURBOQUANT is CUDA-only.
- `sparse_attn_indexer op not present` — Qwen2 does not use sparse attention; this warning is safe to ignore.
- `--model option is deprecated` — cosmetic, the model still loads correctly.

**Solution:** Documented these as known non-fatal warnings in the deployment log. Added grep filters in the README verification steps to focus on the signals that matter (`Application startup complete`, `Uvicorn running`).

**Lesson:** On ROCm, expect a noisier startup log than CUDA. Build a mental model of which warnings are structural (safe to ignore) vs. which indicate real problems (OOM, missing token, wrong model name).

---

### Challenge 4 — Model cold start time

**Problem:** The 61 GiB Qwen2.5-32B model takes 3–6 minutes to load on first start (or after a container restart). During this window, NGINX returns `502 Bad Gateway` for all inference requests, which looks like a broken deployment.

**Solution:**
- Added a Docker healthcheck to vLLM (`curl /health`, 120s start period, 5 retries) so `docker compose ps` accurately reflects readiness.
- The `openwebui` service depends on `nginx`, which depends on `vllm`, so the dependency chain is explicit.
- The deployment log documents the exact timeline of model loading milestones so operators know what to expect.
- The `hf_cache` named volume ensures the 61 GiB model is only downloaded once; subsequent restarts load from disk in ~22s.

**Lesson:** For large model deployments, health checks and startup probes are not optional. Without them, orchestrators and operators cannot distinguish "still loading" from "broken".

---

### Challenge 5 — Self-signed TLS and browser trust

**Problem:** Self-signed certificates cause browser warnings and `curl` failures by default. This creates friction for developers and makes it hard to distinguish real TLS errors from expected cert warnings.

**Solution:**
- Generated a 2048-bit RSA cert with a 825-day validity (the maximum Chrome accepts for self-signed certs) and a proper SAN (`subjectAltName=DNS:localhost,IP:127.0.0.1`).
- Documented the `curl -k` shortcut for quick tests and the `--cacert` option for scripted tests.
- Provided OS-specific instructions for trusting the cert system-wide.
- The `gen-certs.sh` script is idempotent and can be re-run on any new host.

**Lesson:** For production, replace the self-signed cert with a cert from a trusted CA (Let's Encrypt, internal PKI). Self-signed certs are acceptable for internal/dev deployments but require explicit trust configuration on every client.

---

### Challenge 6 — Prometheus scraping vLLM metrics before any requests

**Problem:** Several vLLM metrics (e.g., `vllm:e2e_request_latency_seconds_count`) are not emitted until at least one inference request has been processed. Running the observability test immediately after startup results in false failures.

**Solution:** The observability test documentation notes that a warm-up request should be sent before running metric presence checks. The SRE test suite sends a models-list request as part of availability checks, which is sufficient to initialize most counters.

**Lesson:** Metrics that are only emitted after activity (lazy initialization) are a common gotcha in observability validation. Always send at least one representative request before asserting metric presence.

---

### Challenge 7 — GPU memory planning for KV cache

**Problem:** Setting `--gpu-memory-utilization` too high causes vLLM to OOM during CUDA graph capture. Setting it too low wastes KV cache capacity and reduces throughput.

**Solution:** Set `--gpu-memory-utilization 0.92` (92%), leaving 8% headroom for ROCm runtime overhead. With the MI300X's 192 GiB HBM3, this yields ~112 GiB for KV cache after the 61 GiB model weights, supporting ~461,000 tokens of context capacity. `--max-model-len 32768` and `--max-num-batched-tokens 8192` are tuned to balance throughput and latency.

**Lesson:** GPU memory planning for LLM inference is a three-way tradeoff between model weights, KV cache size, and runtime overhead. Always leave at least 5–8% headroom on ROCm.

---

### Challenge 8 — Docker Compose `version` field deprecation

**Problem:** Docker Compose v2 (the current standard) ignores the `version:` field in `docker-compose.yml` and emits a warning: `the attribute 'version' is obsolete`. This is cosmetic but adds noise to CI/CD logs.

**Solution:** Documented as a known non-fatal warning. The fix is to remove the `version: "3.9"` line from `docker-compose.yml`. It was left in place for compatibility with older tooling that may still be in use.

**Lesson:** Docker Compose v2 does not require a `version` field. New projects should omit it entirely.

---

*End of Runbook*
