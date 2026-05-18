# LLM Inference Stack — Deployment Log

**Date:** 2026-05-18  
**Operator:** Kiro (automated deployment)  
**Environment:** Linux, AMD MI300X GPU  
**Stack:** vLLM (ROCm) · NGINX · OpenWebUI · Prometheus · Grafana · node-exporter · cAdvisor

---

## Step 1 — Prerequisites Check

**Time:** 2026-05-18T03:59 UTC

| Check | Result |
|---|---|
| Docker version | 29.5.0 |
| Docker Compose version | v5.1.3 |
| GPU | AMD MI300X (1x), 750W TDP cap |
| /dev/kfd | ✅ present |
| /dev/dri | ✅ present (card0–card8, renderD128–136) |
| ROCm SMI | GPU at 37°C, 143W, VRAM 0% (idle) |

All prerequisites met. No action required.

---

## Step 2 — Environment Configuration

**Time:** 2026-05-18T03:59 UTC

`.env` already present and configured:
- `HF_TOKEN` — set (Hugging Face token for model download)
- `GRAFANA_ADMIN_PASSWORD` — set

No changes needed.

---

## Step 3 — Docker Compose Up

**Time:** 2026-05-18T04:00 UTC

**Command run:**
```bash
cd /root/vllm/llm-inference-stack
docker compose up -d
```

**Result:** All 7 images pulled and all containers started successfully.

Images pulled:
- `vllm/vllm-openai-rocm:latest` (~7.3 GB)
- `nginx:stable`
- `ghcr.io/open-webui/open-webui:main`
- `prom/prometheus:latest`
- `grafana/grafana:latest`
- `prom/node-exporter:latest`
- `gcr.io/cadvisor/cadvisor:latest`

**Warning observed (non-fatal):**
```
the attribute `version` is obsolete, it will be ignored
```
This is a cosmetic warning from Docker Compose v2+ — the `version: "3.9"` field in `docker-compose.yml` is no longer needed. No functional impact.

---

## Step 4 — Monitoring & Troubleshooting

**Time:** 2026-05-18T04:03–04:06 UTC

### 4.1 Initial container status (T+10s)

All 7 containers were `Up`. Three showed `health: starting` as expected:
- `vllm` — loading 61 GiB model
- `openwebui` — waiting for backend
- `cadvisor` — initializing

### 4.2 vLLM model loading

Monitored via container log file at `/var/lib/docker/containers/<id>/<id>-json.log`.

Timeline:
| Time (UTC) | Event |
|---|---|
| 04:03:38 | vLLM 0.21.0 started, model = `Qwen/Qwen2.5-32B-Instruct` |
| 04:03:47 | Architecture resolved: `Qwen2ForCausalLM`, max_seq_len=32768 |
| 04:03:55 | V1 LLM engine initialized (dtype=bfloat16, TP=1) |
| 04:03:57 | Starting to load model weights from HuggingFace cache |
| 04:04:37 | HF weights downloaded (37.9s), checkpoint size: 61.03 GiB |
| 04:04:37–04:04:59 | Loading 17 safetensors shards (~1.33s/shard) |
| 04:04:59 | Weights loaded: 22.45s, total model load: 61.474s |
| 04:05:07–04:05:19 | torch.compile (Dynamo + Inductor): 19.81s |
| 04:05:21 | Warmup run: 2.00s |
| 04:05:25 | KV cache: 112.56 GiB available, 461,040 tokens capacity |
| 04:05:25 | CUDA graph capture: 51 graphs in ~4s |
| ~04:05:40 | `Application startup complete.` — vLLM ready |

**No errors encountered during model loading.**

Notable warnings (non-fatal):
- `--model` option deprecated in favor of positional arg (cosmetic, no impact)
- `TURBOQUANT` backend incompatible with `AttentionType.DECODER`, overridden with `ROCM_ATTN` (expected on ROCm)
- `sparse_attn_indexer` op not present in model (expected for Qwen2)

### 4.3 Other services

| Service | Status | Notes |
|---|---|---|
| NGINX | ✅ No errors | Config loaded, IPv6 enabled |
| Prometheus | ✅ No errors | Config loaded, TSDB started, ready |
| Grafana | ✅ No errors | v13.0.1, database ok |
| node-exporter | ✅ No errors | Started immediately |
| cAdvisor | ✅ Healthy | Started immediately |
| OpenWebUI | ✅ Healthy | Connected to NGINX backend |

---

## Step 5 — Verification

**Time:** 2026-05-18T04:06 UTC

### 5.1 Container health

```
NAME            STATUS
cadvisor        Up (healthy)
grafana         Up
nginx           Up
node-exporter   Up
openwebui       Up (healthy)
prometheus      Up
vllm            Up (healthy)
```

All 7 containers running. vLLM, openwebui, cadvisor all passed health checks.

### 5.2 API via NGINX

```bash
curl http://localhost:8080/v1/models
```

Response:
```json
{
  "object": "list",
  "data": [{
    "id": "Qwen/Qwen2.5-32B-Instruct",
    "object": "model",
    "max_model_len": 32768
  }]
}
```
✅ Model listed correctly.

### 5.3 Chat completion test

```bash
curl http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dummy" \
  -d '{"model":"Qwen/Qwen2.5-32B-Instruct","messages":[{"role":"user","content":"Hello! Reply in one sentence."}],"max_tokens":50}'
```

Response:
```json
{
  "model": "Qwen/Qwen2.5-32B-Instruct",
  "choices": [{"message": {"role": "assistant", "content": "Hello there!"}}],
  "usage": {"prompt_tokens": 36, "completion_tokens": 4, "total_tokens": 40}
}
```
✅ Inference working end-to-end through NGINX.

### 5.4 Prometheus scraping

```bash
curl http://localhost:9090/api/v1/targets
```

| Job | Health |
|---|---|
| vllm | ✅ up |
| node-exporter | ✅ up |
| cadvisor | ✅ up |

### 5.5 Grafana

- URL: http://localhost:3000
- Version: 13.0.1
- Database: ok
- Login: `admin` / `<GRAFANA_ADMIN_PASSWORD>`
- Pre-provisioned dashboard: **vLLM Inference Stack** (under Dashboards)

---

## Summary

| Service | URL | Status |
|---|---|---|
| API Gateway (NGINX) | http://localhost:8080/v1/ | ✅ Healthy |
| OpenWebUI | http://localhost:8088 | ✅ Healthy |
| Grafana | http://localhost:3000 | ✅ Healthy |
| Prometheus | http://localhost:9090 | ✅ Healthy |

**Total deployment time:** ~6 minutes (dominated by image pulls + model loading)  
**Model:** Qwen/Qwen2.5-32B-Instruct (61 GiB, bfloat16)  
**GPU memory used:** ~61 GiB model + 112 GiB KV cache available  
**Issues encountered:** None (one cosmetic warning about obsolete `version` field)

---

## Known Issues / Recommendations

1. **Obsolete `version` field** — Remove `version: "3.9"` from `docker-compose.yml` to suppress the warning. No functional impact.
2. **vLLM port 8000 not exposed** — By design. All traffic routes through NGINX on port 8080 with rate limiting (10 req/s, burst 20).
3. **Model re-download on first run** — The 61 GiB model is cached in the `hf_cache` Docker volume. Subsequent restarts will load from cache (~22s for weights).
