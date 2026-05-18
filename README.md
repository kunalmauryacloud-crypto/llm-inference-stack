# LLM Inference Stack

Production-grade LLM inference system using vLLM (ROCm/MI300X), NGINX, OpenWebUI, Prometheus, and Grafana.

## Folder Structure

```
llm-inference-stack/
├── docker-compose.yml
├── .env.example
├── .gitignore
├── nginx/
│   ├── nginx.conf
│   ├── gen-certs.sh        # generates self-signed TLS cert + key
│   └── certs/              # git-ignored; created by gen-certs.sh
│       ├── nginx.crt
│       └── nginx.key
├── prometheus/
│   └── prometheus.yml
└── grafana/
    └── provisioning/
        ├── datasources/
        │   └── prometheus.yml
        └── dashboards/
            ├── dashboards.yml
            └── vllm-dashboard.json
```

## Prerequisites

- Docker + Docker Compose v2
- AMD GPU (MI300X) with ROCm drivers installed
- `/dev/kfd` and `/dev/dri` accessible
- Hugging Face account with access to `Qwen/Qwen2.5-32B-Instruct`

## Setup

```bash
cp .env.example .env
# Edit .env and set HF_TOKEN and GRAFANA_ADMIN_PASSWORD
```

## TLS Setup (Self-Signed)

NGINX terminates TLS on port 8443. HTTP on port 8080 redirects to HTTPS automatically.

**Generate the certificate (one-time):**

```bash
bash nginx/gen-certs.sh
```

This creates `nginx/certs/nginx.crt` and `nginx/certs/nginx.key` — a 2048-bit RSA certificate valid for 825 days, covering `localhost` and `127.0.0.1`.

> The `nginx/certs/` directory is git-ignored. Re-run `gen-certs.sh` on each new deployment host.

**Trust the cert in your browser (optional):**

```bash
# Linux (system-wide)
sudo cp nginx/certs/nginx.crt /usr/local/share/ca-certificates/llm-stack.crt
sudo update-ca-certificates

# macOS
sudo security add-trusted-cert -d -r trustRoot \
  -k /Library/Keychains/System.keychain nginx/certs/nginx.crt
```

**curl with self-signed cert:**

```bash
# Skip verification (quick test)
curl -k https://localhost:8443/v1/models

# Or pass the cert explicitly
curl --cacert nginx/certs/nginx.crt https://localhost:8443/v1/models
```

## Run

```bash
# 1. Generate certs (first time only)
bash nginx/gen-certs.sh

# 2. Start the stack
docker compose up -d
```

## Service Ports

| Service      | URL                           |
|--------------|-------------------------------|
| API Gateway  | https://localhost:8443/v1/    |
| API Gateway  | http://localhost:8080 → 8443  |
| OpenWebUI    | http://localhost:8088         |
| Grafana      | http://localhost:3000         |
| Prometheus   | http://localhost:9090         |

## Verification Steps

### 1. Check vLLM is ready

```bash
docker logs vllm --follow | grep -E "Uvicorn running|Application startup complete"
```

Expected output:
```
INFO:     Uvicorn running on http://0.0.0.0:8000 (Press CTRL+C to quit)
```

### 2. Test the API via NGINX

```bash
curl http://localhost:8080/v1/models
```

Expected output: JSON with `Qwen/Qwen2.5-32B-Instruct` listed.

### 3. Send a test prompt

```bash
curl http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dummy" \
  -d '{
    "model": "Qwen/Qwen2.5-32B-Instruct",
    "messages": [{"role": "user", "content": "Hello!"}],
    "max_tokens": 50
  }'
```

### 4. Check Prometheus scraping vLLM

```bash
curl http://localhost:9090/api/v1/targets | python3 -m json.tool | grep -A3 vllm
```

All targets should show `"health": "up"`.

### 5. Open Grafana

Navigate to http://localhost:3000, log in with `admin` / `<GRAFANA_ADMIN_PASSWORD>`.  
The **vLLM Inference Stack** dashboard is pre-provisioned under Dashboards.

## Debugging

### NGINX errors
```bash
docker logs nginx
```

### Container networking
```bash
docker network inspect llm-inference-stack_backend
# Verify all containers are on the same network
```

### Model loading issues
```bash
docker logs vllm 2>&1 | grep -E "ERROR|WARNING|Loading"
# Common causes: insufficient GPU memory, missing HF_TOKEN, wrong model name
```

### vLLM not reachable from NGINX
```bash
docker exec nginx curl -s http://vllm:8000/health
# Should return: {"status":"ok"}
```

## SRE Test Suite

This project ships a purpose-built test suite that demonstrates SRE principles: **SLO validation, observability coverage, rate-limit enforcement, and chaos/recovery testing** — not just "does it start".

```
tests/
├── sre_test_suite.sh      # Core runner: availability, latency SLOs, rate limiting, security, container health
├── load_test.py           # Throughput & p95/p99 latency under sustained load
├── observability_test.sh  # Prometheus targets, vLLM metric presence, Grafana datasource
└── chaos_test.sh          # Container restart recovery, restart policy validation
```

### Run all tests

```bash
# 1. Core SRE checks (availability + security + rate limiting)
bash tests/sre_test_suite.sh

# 2. Observability stack validation
bash tests/observability_test.sh

# 3. Load test — 3 req/s for 30s, reports p50/p95/p99 vs SLOs
python3 tests/load_test.py

# 4. Chaos — restart NGINX/Prometheus, verify auto-recovery
bash tests/chaos_test.sh
```

### What each test proves

| Test | SRE Concern | What it validates |
|------|-------------|-------------------|
| `sre_test_suite.sh` | Availability & Security | All services up, metrics endpoint blocked, vLLM not directly exposed, rate limiting active |
| `load_test.py` | Reliability SLOs | p95 latency ≤ 30s, error rate < 1%, throughput ≥ 2 req/s |
| `observability_test.sh` | Observability | All Prometheus targets `up`, 5 key vLLM metrics present, Grafana datasource healthy |
| `chaos_test.sh` | Resilience | NGINX/Prometheus recover after restart, `unless-stopped` policy on all services |

### SLO targets

| SLO | Target | Measured by |
|-----|--------|-------------|
| API availability | 100% containers running | `sre_test_suite.sh` |
| p95 inference latency | ≤ 30s | `load_test.py` |
| Error rate (non-429) | < 1% | `load_test.py` |
| Metrics coverage | 5 vLLM metrics scraped | `observability_test.sh` |
| Recovery time (NGINX) | < 30s | `chaos_test.sh` |

## Production Notes

- **vLLM is hidden behind NGINX**: Direct port 8000 is not exposed externally. All traffic goes through the rate-limited API gateway.
- **Internal networking**: Services communicate over the `backend` Docker network. Only NGINX (8080) and OpenWebUI (8088) are exposed to the host.
- **Rate limiting**: NGINX enforces 10 req/s per IP with a burst of 20, protecting vLLM from being overwhelmed.
- **Observability**: Prometheus scrapes vLLM `/metrics`, node-exporter, and cAdvisor every 15s. Grafana dashboards cover LLM latency, throughput, queue depth, KV cache, and host/container resources.
