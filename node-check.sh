#!/usr/bin/env bash
# =====================================================================
#  OrcaNode Node Check  —  read-only health report for a Lightchain worker
#  https://orcanode.win  (paste the output into the "Node Check" page)
#
#  What this script does:
#    * Looks at Docker, the GPU, Ollama, disk, memory, the worker
#      container or service, and the worker log.
#    * Prints ONLY short labeled lines like:  CHECK ollama_up=yes
#
#  What it never does:
#    * It changes nothing. No sudo, no restarts, no installs, no writes.
#    * It never reads your key files or your env file.
#    * It never sends anything anywhere. The only network calls are a
#      local check of Ollama (127.0.0.1) and one public "what chain is
#      this" question to the Lightchain RPC.
#    * Every line it prints passes through a filter that blanks private
#      keys (64 hex characters), seed-phrase-like word runs, and any
#      line that mentions a key, secret, password, mnemonic or token.
#
#  Usage:   bash node-check.sh            (standard report)
#           bash node-check.sh --logs     (also adds the last 20
#                                          WARN/ERROR log lines, redacted)
# =====================================================================

set -u
WANT_LOGS=0
[ "${1:-}" = "--logs" ] && WANT_LOGS=1

RPC="https://rpc.mainnet.lightchain.ai"
NAME="lightchain-worker"           # container / service name in the guides
OLLAMA="http://127.0.0.1:11434"

# ---------- redaction filter: everything printed goes through this ----------
redact() {
  sed -E \
    -e '/[Pp][Rr][Ii][Vv][Aa][Tt][Ee]_?[Kk][Ee][Yy]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Mm][Nn][Ee][Mm][Oo][Nn][Ii][Cc]|[Tt][Oo][Kk][Ee][Nn]/d' \
    -e 's/(0x)?[0-9a-fA-F]{64}/[hidden-64hex]/g' \
    -e 's/\b([a-z]{3,8}[ ]+){11,}[a-z]{3,8}\b/[hidden-words]/g'
}
out() { printf 'CHECK %s=%s\n' "$1" "$2" | redact; }
have() { command -v "$1" >/dev/null 2>&1; }

{
echo "# OrcaNode node-check v1 (read-only). Paste everything below into orcanode.win -> Node Check."
out report_time "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
out os "$( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || uname -s)"
out cpu_cores "$(nproc 2>/dev/null || echo unknown)"

# ---------- memory and disk ----------
if [ -r /proc/meminfo ]; then
  out ram_total_gb "$(awk '/MemTotal/ {printf "%.1f", $2/1048576}' /proc/meminfo)"
  out ram_free_gb  "$(awk '/MemAvailable/ {printf "%.1f", $2/1048576}' /proc/meminfo)"
fi
out disk_free_gb "$(df -BG --output=avail / 2>/dev/null | tail -1 | tr -dc '0-9')"

# ---------- GPU ----------
if have nvidia-smi; then
  G="$(nvidia-smi --query-gpu=name,memory.total,memory.free,driver_version,utilization.gpu --format=csv,noheader,nounits 2>/dev/null | head -1)"
  if [ -n "$G" ]; then
    IFS=',' read -r gname gtot gfree gdrv gutil <<<"$G"
    out gpu_name "$(echo $gname)"
    out vram_total_mb "$(echo $gtot)"
    out vram_free_mb "$(echo $gfree)"
    out gpu_driver "$(echo $gdrv)"
    out gpu_util_pct "$(echo $gutil)"
  else
    out gpu_name "nvidia-smi-error"
  fi
  # Programs OTHER than Ollama using the GPU (counts and MB only, no names printed).
  # Browsers and the desktop use a little GPU memory; that is normal. "Heavy" = 1 GB or more.
  OAPPS="$(nvidia-smi --query-compute-apps=process_name,used_memory --format=csv,noheader,nounits 2>/dev/null | grep -vi ollama)"
  out gpu_other_procs "$(echo "$OAPPS" | grep -c .)"
  out gpu_other_heavy "$(echo "$OAPPS" | awk -F', ' '$NF+0 >= 1024' | grep -c .)"
  out gpu_other_mem_mb "$(echo "$OAPPS" | awk -F', ' '{s+=$NF} END {print s+0}')"
else
  out gpu_name "none-found"
fi

# ---------- Docker ----------
WTYPE="none"
if have docker; then
  out docker_installed yes
  if docker info >/dev/null 2>&1; then
    out docker_running yes
    ST="$(docker inspect "$NAME" --format '{{.State.Status}}' 2>/dev/null)"
    if [ -n "$ST" ]; then
      WTYPE="docker"
      out worker_container_up "$([ "$ST" = running ] && echo yes || echo "no-$ST")"
      out worker_restarts "$(docker inspect "$NAME" --format '{{.RestartCount}}' 2>/dev/null)"
      out worker_image "$(docker inspect "$NAME" --format '{{.Config.Image}}' 2>/dev/null)"
      SA="$(docker inspect "$NAME" --format '{{.State.StartedAt}}' 2>/dev/null)"
      if [ -n "$SA" ] && S=$(date -d "$SA" +%s 2>/dev/null); then
        out worker_uptime_min "$(( ($(date +%s) - S) / 60 ))"
      fi
      # Only these non-secret settings are read from the container. Nothing else.
      docker inspect "$NAME" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
        | grep -E '^(SORTITION_ENABLED|SUPPORTED_MODELS|MAX_CONCURRENT_JOBS|CHAIN_ID|OLLAMA_URL)=' \
        | while IFS='=' read -r k v; do out "cfg_$(echo "$k" | tr 'A-Z' 'a-z')" "$v"; done
    else
      out worker_container_up "not-found"
    fi
  else
    out docker_running "no-or-no-permission"
  fi
else
  out docker_installed no
fi

# Official installer (Rails) runs the worker as a system service instead
if [ "$WTYPE" = none ] && have systemctl; then
  SS="$(systemctl is-active "$NAME" 2>/dev/null)"
  if [ -n "$SS" ] && [ "$SS" != "inactive" ] || systemctl list-unit-files "$NAME.service" 2>/dev/null | grep -q "$NAME"; then
    WTYPE="systemd"
    out worker_service_active "$SS"
    out worker_restarts "$(systemctl show "$NAME" -p NRestarts --value 2>/dev/null)"
    TS="$(systemctl show "$NAME" -p ActiveEnterTimestamp --value 2>/dev/null)"
    if [ -n "$TS" ] && S=$(date -d "$TS" +%s 2>/dev/null); then
      out worker_uptime_min "$(( ($(date +%s) - S) / 60 ))"
    fi
  fi
fi
out worker_type "$WTYPE"

# ---------- Ollama ----------
if have curl && TAGS="$(curl -s -m 5 "$OLLAMA/api/tags" 2>/dev/null)" && [ -n "$TAGS" ]; then
  out ollama_up yes
  MODELS="$(echo "$TAGS" | grep -oE '"name":"[^"]+"' | cut -d'"' -f4 | tr '\n' ',' | sed 's/,$//')"
  out ollama_models "$MODELS"
  # The worker asks Ollama for "llama3-8b" (dash). The guide makes that alias
  # with:  ollama cp llama3:8b llama3-8b
  echo ",$MODELS," | grep -qE ',llama3-8b(:latest)?,' \
    && out model_llama3_8b_present yes || out model_llama3_8b_present no
  echo ",$MODELS," | grep -qE ',llama3:8b,' \
    && out model_llama3_base_present yes || out model_llama3_base_present no
  # The chain uses these exact names. Each must appear exactly like this in "ollama list".
  echo ",$MODELS," | grep -qE ',gemma4:e2b,' \
    && out model_gemma4_e2b_present yes || out model_gemma4_e2b_present no
  echo ",$MODELS," | grep -qE ',qwen3-vl:8b,' \
    && out model_qwen3_vl_8b_present yes || out model_qwen3_vl_8b_present no
  # How many models are loaded in GPU memory right now (one is best on a small card)
  PS="$(curl -s -m 5 "$OLLAMA/api/ps" 2>/dev/null)"
  [ -n "$PS" ] && out ollama_models_loaded "$(echo "$PS" | grep -oE '"name":"[^"]+"' | wc -l)"
else
  out ollama_up no
fi
# Two Ollama memory settings, read from the ollama service only (nothing else printed)
if have systemctl; then
  systemctl show ollama -p Environment --value 2>/dev/null | tr ' ' '\n' \
    | grep -E '^OLLAMA_(MAX_LOADED_MODELS|KEEP_ALIVE)=' \
    | while IFS='=' read -r k v; do out "cfg_$(echo "$k" | tr 'A-Z' 'a-z')" "$v"; done
fi

# ---------- tools and network ----------
have cast && out cast_installed yes || out cast_installed no
if have curl; then
  T0=$(date +%s%N)
  CID="$(curl -s -m 8 -H 'content-type: application/json' \
        -d '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' "$RPC" \
        | grep -oE '"result":"0x[0-9a-fA-F]+"' | cut -d'"' -f4)"
  T1=$(date +%s%N)
  if [ -n "$CID" ]; then
    out rpc_reachable yes
    out rpc_chain_id "$((CID))"
    out rpc_ms "$(( (T1 - T0) / 1000000 ))"
  else
    out rpc_reachable no
  fi
fi

# ---------- worker log (read-only) ----------
LOGS=""
if [ "$WTYPE" = docker ]; then
  LOGS="$(docker logs --since 24h "$NAME" 2>&1)"
  ADDR_SRC="$(docker logs "$NAME" 2>&1 | head -200)"
elif [ "$WTYPE" = systemd ]; then
  LOGS="$(journalctl -u "$NAME" --since '24 hours ago' --no-pager 2>/dev/null)"
  ADDR_SRC="$(journalctl -u "$NAME" --no-pager -n 400 2>/dev/null)"
fi
if [ -n "$LOGS" ]; then
  # The public worker address appears in the startup lines of the log.
  ADDR="$( (echo "${ADDR_SRC:-}"; echo "$LOGS") | grep -oE '"(address|worker|workerAddress)":"0x[0-9a-fA-F]{40}"' | head -1 | cut -d'"' -f4)"
  [ -z "$ADDR" ] && ADDR="$( (echo "${ADDR_SRC:-}"; echo "$LOGS") | grep -oiE '(worker|address)[ =:]+0x[0-9a-fA-F]{40}' | head -1 | grep -oE '0x[0-9a-fA-F]{40}')"
  [ -n "$ADDR" ] && out worker_address "$ADDR"
  echo "$LOGS" | grep -q 'sortition mode enabled' && out log_sortition yes
  # Current workers log "external worker profile: sortition ..." at startup. No profile line = no jobs.
  (echo "${ADDR_SRC:-}"; echo "$LOGS") | grep -q 'external worker profile: sortition\|sortition mode enabled' \
    && out sortition_profile_seen yes || out sortition_profile_seen no
  echo "$LOGS" | grep -q 'authenticated with worker-gateway\|gateway stream connected' && out log_gateway_connected yes
  out jobs_completed_24h "$(echo "$LOGS" | grep -c '"job completed"\|job completed')"
  out jobs_failed_24h "$(echo "$LOGS" | grep -c '"job failed"\|job failed')"
  out warn_lines_24h "$(echo "$LOGS" | grep -c '"level":"WARN"\|level=WARN\| WARN ')"
  out error_lines_24h "$(echo "$LOGS" | grep -c '"level":"ERROR"\|level=ERROR\| ERROR ')"
  out rpc_timeouts_24h "$(echo "$LOGS" | grep -ci 'eligibleNow check failed\|context deadline exceeded\|i/o timeout')"
  # Known problem patterns (counts only, no log text is printed)
  out claims_24h "$(echo "$LOGS" | grep -c 'claimed session')"
  out empty_thinking_24h "$(echo "$LOGS" | grep -c 'whole generation arrived as thinking')"
  out deadline_miss_24h "$(echo "$LOGS" | grep -c 'cannot settle before its on-chain deadline')"
  out deadline_clamped_24h "$(echo "$LOGS" | grep -c 'deadline guard')"
  out nonce_errors_24h "$(echo "$LOGS" | grep -ci 'nonce too low')"
  out repeat_abort_24h "$(echo "$LOGS" | grep -c 'token repeat limit reached')"
  out blob_submit_fail_24h "$(echo "$LOGS" | grep -c 'blob tx rejected\|blob tx WaitMined failed')"
  out gateway_auths_24h "$(echo "$LOGS" | grep -c 'authenticated with worker-gateway')"
  LAST="$(echo "$LOGS" | grep 'job completed' | tail -1 | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}' | head -1)"
  if [ -n "$LAST" ] && L=$(date -u -d "${LAST}Z" +%s 2>/dev/null); then
    out last_job_age_min "$(( ($(date +%s) - L) / 60 ))"
  else
    out last_job_age_min "none-in-24h"
  fi
  LASTCLAIM="$(echo "$LOGS" | grep 'claimed session' | tail -1 | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}' | head -1)"
  if [ -n "$LASTCLAIM" ] && L=$(date -u -d "${LASTCLAIM}Z" +%s 2>/dev/null); then
    out last_claim_age_min "$(( ($(date +%s) - L) / 60 ))"
  fi
  if [ "$WANT_LOGS" = 1 ]; then
    echo "# last WARN/ERROR lines (redacted):"
    # IP addresses are blanked too, so your home connection is not shared.
    echo "$LOGS" | grep -E 'WARN|ERROR' | tail -20 \
      | sed -E -e 's/\[[0-9a-fA-F:.%a-z]{6,}\](:[0-9]+)?/[ip-hidden]/g' \
               -e 's/\b([0-9a-fA-F]{1,4}:){5,7}[0-9a-fA-F]{1,4}\b/[ip-hidden]/g' \
               -e 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]+)?\b/[ip-hidden]/g' \
      | cut -c1-300 | sed 's/^/LOG /' | redact
  fi
else
  out worker_log "not-readable"
fi
echo "# end of report"
} 2>/dev/null
