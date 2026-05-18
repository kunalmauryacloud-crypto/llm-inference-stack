#!/usr/bin/env bash
# SRE Test Suite — LLM Inference Stack
# Tests: availability, latency SLOs, rate limiting, observability, security
set -euo pipefail

API="http://localhost:8080"
PROMETHEUS="http://localhost:9090"
GRAFANA="http://localhost:3000"
MODEL="Qwen/Qwen2.5-32B-Instruct"

PASS=0; FAIL=0; WARN=0

# ── helpers ──────────────────────────────────────────────────────────────────
green() { echo -e "\033[32m✔ $*\033[0m"; }
red()   { echo -e "\033[31m✘ $*\033[0m"; }
yellow(){ echo -e "\033[33m⚠ $*\033[0m"; }

pass() { green "$1"; PASS=$((PASS+1)); }
fail() { red   "$1"; FAIL=$((FAIL+1)); }
warn() { yellow "$1"; WARN=$((WARN+1)); }

assert_http() {
  local label=$1 url=$2 expected=${3:-200}
  local code; code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$url")
  if [[ "$code" == "$expected" ]]; then pass "$label (HTTP $code)"; else fail "$label — got $code, want $expected"; fi
}

assert_contains() {
  local label=$1 url=$2 pattern=$3
  local body; body=$(curl -s --max-time 10 "$url")
  if echo "$body" | grep -q "$pattern"; then pass "$label"; else fail "$label — pattern '$pattern' not found"; fi
}

assert_latency() {
  local label=$1 url=$2 max_ms=$3
  local ms; ms=$(curl -s -o /dev/null -w "%{time_total}" --max-time 10 "$url" | awk '{printf "%d", $1*1000}')
  if [ "$ms" -le "$max_ms" ]; then pass "$label (${ms}ms ≤ ${max_ms}ms)"; else warn "$label — ${ms}ms > ${max_ms}ms SLO"; fi
}

# ── 1. AVAILABILITY ───────────────────────────────────────────────────────────
echo -e "\n\033[1m[1/5] AVAILABILITY\033[0m"
assert_http  "NGINX health endpoint"        "$API/health"
assert_http  "Models list endpoint"         "$API/v1/models"
assert_http  "Prometheus UI"                "$PROMETHEUS/-/healthy"
assert_http  "Grafana UI"                   "$GRAFANA/api/health"
assert_contains "Model registered in API"  "$API/v1/models" "$MODEL"

# ── 2. LATENCY SLOs ──────────────────────────────────────────────────────────
echo -e "\n\033[1m[2/5] LATENCY SLOs\033[0m"
assert_latency "Health check p99 < 200ms"  "$API/health"       200
assert_latency "Models list < 500ms"       "$API/v1/models"    500
assert_latency "Prometheus query < 1000ms" "$PROMETHEUS/-/healthy" 1000

# ── 3. RATE LIMITING ─────────────────────────────────────────────────────────
echo -e "\n\033[1m[3/5] RATE LIMITING (NGINX 10 req/s, burst=20)\033[0m"
echo "  Sending 25 rapid requests..."
rate_429=0; rate_ok=0
for i in $(seq 1 25); do
  code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "$API/v1/models")
  if [[ "$code" == "429" ]]; then rate_429=$((rate_429+1)); else rate_ok=$((rate_ok+1)); fi
done
echo "  Results: ${rate_ok} OK, ${rate_429} rate-limited"
if [ "$rate_429" -gt 0 ]; then pass "Rate limiting is active (${rate_429}/25 requests throttled)"
else warn "No 429s observed — burst may have absorbed all requests"; fi

# ── 4. SECURITY ───────────────────────────────────────────────────────────────
echo -e "\n\033[1m[4/5] SECURITY\033[0m"
code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "$API/metrics")
if [[ "$code" == "403" ]]; then pass "Metrics endpoint blocked externally (403)"
else fail "Metrics endpoint exposed! Got $code (want 403)"; fi

# vLLM direct port should not be reachable from host
code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "http://localhost:8000/health" 2>/dev/null || echo "000")
if [[ "$code" == "000" ]]; then pass "vLLM port 8000 not exposed to host"
else warn "vLLM port 8000 reachable directly (expected internal-only)"; fi

# ── 5. CONTAINER HEALTH ───────────────────────────────────────────────────────
echo -e "\n\033[1m[5/5] CONTAINER HEALTH\033[0m"
for svc in vllm nginx prometheus grafana node-exporter cadvisor; do
  status=$(docker inspect --format='{{.State.Status}}' "$svc" 2>/dev/null || echo "missing")
  health=$(docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' "$svc" 2>/dev/null || echo "missing")
  if [[ "$status" == "running" ]]; then
    if [[ "$health" == "unhealthy" ]]; then fail "$svc: running but unhealthy"
    else pass "$svc: $status (health: $health)"; fi
  else
    fail "$svc: $status"
  fi
done

# ── SUMMARY ───────────────────────────────────────────────────────────────────
echo -e "\n\033[1m━━━ RESULTS ━━━\033[0m"
echo -e "  \033[32mPASS: $PASS\033[0m  \033[31mFAIL: $FAIL\033[0m  \033[33mWARN: $WARN\033[0m"
if [ "$FAIL" -eq 0 ]; then echo -e "\033[32mAll critical checks passed.\033[0m"
else echo -e "\033[31m$FAIL critical check(s) failed.\033[0m"; exit 1; fi
