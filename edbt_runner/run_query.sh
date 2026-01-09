#!/usr/bin/env bash
# GeoEKuiper runner for edbt_bench.
#
# This script starts an eKuiper container under edge-like resource caps,
# optionally registers the SNCB stream and the selected EDBT rule (Q1–Q6),
# samples docker stats for CPU / memory for the configured duration, and
# emits a compact JSON summary consumed by edbt_bench/scripts/run_edge_constrained.py.
#
# Usage (from EDBT26comparisons root):
#   bash GeoEKuiper/edbt_runner/run_query.sh Q2 ../edbt_bench/workloads/steady_20k.yaml

set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "Usage: $0 <Q1..Q9> <workload_yaml>" >&2
  exit 1
fi

QUERY="$1"
WORKLOAD="$2"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RULE_DIR="${ROOT_DIR}/edbt_runner"
MAIN_ROOT="$(cd "${ROOT_DIR}/.." && pwd)"
PYTHON_BIN="${PYTHON_BIN:-python3}"

# Normalize query name to uppercase.
QUERY_UPPER="$(printf '%s' "$QUERY" | tr '[:lower:]' '[:upper:]')"

case "${QUERY_UPPER}" in
  Q1) RULE_FILE="q1_rule.json"; RULE_ID="edbt_q1_highrisk" ;;
  Q2) RULE_FILE="q2_rule.json"; RULE_ID="edbt_q2_variance" ;;
  Q3) RULE_FILE="q3_rule.json"; RULE_ID="edbt_q3_trajectory" ;;
  Q4) RULE_FILE="q4_rule.json"; RULE_ID="edbt_q4_box_trajectory" ;;
  Q5) RULE_FILE="q5_rule.json"; RULE_ID="edbt_q5_traj_speed_fence" ;;
  Q6) RULE_FILE="q6_rule.json"; RULE_ID="edbt_q6_latitude_deviation" ;;
  Q7) RULE_FILE="q7_rule.json"; RULE_ID="edbt_q7_topk_pairs" ;;
  Q9) RULE_FILE="q9_rule.json"; RULE_ID="edbt_q9_per_device_knn" ;;
  *)
    # Q8 is not implemented for GeoEKuiper in this harness.
    cat <<EOF
{
  "system": "GeoEKuiper",
  "query": "${QUERY_UPPER}",
  "workload": "$(basename "${WORKLOAD}")",
  "error": "query_not_implemented"
}
EOF
    exit 0
    ;;
esac

CPUS="${CPUS:-1}"
MEM="${MEM:-512m}"
DURATION="${DURATION:-30}"
RATE="${RATE:-20000}"
IMAGE="${GEOKUIPER_IMAGE:-}"
if [ -z "${IMAGE}" ]; then
  # Prefer the local benchmark image (built from GeoEkuiper/deploy/docker/Dockerfile),
  # but fall back to the upstream image if it isn't available locally.
  if docker image inspect geoekuiper-sncb:latest >/dev/null 2>&1; then
    IMAGE="geoekuiper-sncb:latest"
  else
    IMAGE="lfedge/ekuiper:latest"
  fi
fi
MQTT_HOST="${MQTT_HOST:-127.0.0.1}"
MQTT_PORT="${MQTT_PORT:-1884}"
START_MQTT_BROKER="${START_MQTT_BROKER:-1}"
KEEP_BROKER="${KEEP_BROKER:-0}"

OUTPUT_DIR="${GEOEKUIPER_OUTPUT_DIR:-${ROOT_DIR}/output}"
SETUP_LOG="${OUTPUT_DIR}/geoekuiper_${QUERY_UPPER}_setup.log"
mkdir -p "$OUTPUT_DIR"
: >"$SETUP_LOG"

pick_free_port() {
  python3 - "$1" <<'PY'
import socket
import sys

preferred = int(sys.argv[1])

def try_bind(port: int) -> bool:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("0.0.0.0", port))
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except Exception:
            pass

if preferred > 0 and try_bind(preferred):
    print(preferred)
else:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("0.0.0.0", 0))
    print(s.getsockname()[1])
    s.close()
PY
}

BROKER_NAME="mosquitto-geoekuiper-${QUERY_UPPER}"
BROKER_STARTED="0"
if [ "${START_MQTT_BROKER}" = "1" ]; then
  CHOSEN_PORT="$(pick_free_port "${MQTT_PORT}")"
  if [ "${CHOSEN_PORT}" != "${MQTT_PORT}" ]; then
    echo "[GeoEKuiper] MQTT_PORT=${MQTT_PORT} busy; using ${CHOSEN_PORT}" >&2
    MQTT_PORT="${CHOSEN_PORT}"
  fi
  # Start a mosquitto broker with an explicit config that allows anonymous access.
  # Mosquitto v2 defaults to a restrictive config; without this, eKuiper may see EOF on connect.
  BROKER_CFG_HOST_PATH="${OUTPUT_DIR}/mosquitto_${QUERY_UPPER}_${MQTT_PORT}.conf"
  cat >"${BROKER_CFG_HOST_PATH}" <<EOF
listener 1883
allow_anonymous true
persistence false
EOF
  docker rm -f "${BROKER_NAME}" >/dev/null 2>&1 || true
  docker run -d --name "${BROKER_NAME}" \
    -p "${MQTT_PORT}:1883" \
    -v "${BROKER_CFG_HOST_PATH}":/mosquitto/config/mosquitto.conf:ro \
    eclipse-mosquitto:2 >/dev/null
  BROKER_STARTED="1"
  # Give mosquitto a moment to accept connections.
  sleep 1
fi

NAME="geoekuiper-${QUERY_UPPER}-${CPUS}c-${MEM}"

# Materialize rule/stream files with the effective MQTT port so:
#  - the stream can ingest from the same broker,
#  - the rule action publishes to the same broker that the host capture listens to.
RULES_TMP_DIR="${OUTPUT_DIR}/rules_tmp_${QUERY_UPPER}_${MQTT_PORT}"
rm -rf "${RULES_TMP_DIR}" >/dev/null 2>&1 || true
mkdir -p "${RULES_TMP_DIR}"
cp -f "${RULE_DIR}/q1_stream.sql" "${RULES_TMP_DIR}/q1_stream.sql"
cp -f "${RULE_DIR}/${RULE_FILE}" "${RULES_TMP_DIR}/${RULE_FILE}"
"${PYTHON_BIN}" - "${RULES_TMP_DIR}/${RULE_FILE}" "${MQTT_PORT}" <<'PY' >/dev/null 2>&1 || true
import json
import os
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
port = int(sys.argv[2])
obj = json.loads(path.read_text(encoding="utf-8"))

def env_float(keys):
    for key in keys:
        raw = os.environ.get(key)
        if raw is None:
            continue
        raw = raw.strip()
        if not raw:
            continue
        try:
            return float(raw)
        except ValueError:
            continue
    return None

size_ms = env_float(["WINDOW_SIZE_MS", "WINDOW_SIZE_MILLISECONDS"])
if size_ms is None:
    size_sec = env_float(["WINDOW_SIZE_SEC", "WINDOW_SIZE_SECONDS"])
    if size_sec is not None:
        size_ms = size_sec * 1000.0

slide_ms = env_float(["WINDOW_SLIDE_MS", "WINDOW_ADVANCE_MS"])
if slide_ms is None:
    slide_sec = env_float(["WINDOW_SLIDE_SEC", "WINDOW_ADVANCE_SEC"])
    if slide_sec is not None:
        slide_ms = slide_sec * 1000.0

sql = obj.get("sql")
if isinstance(sql, str) and size_ms:
    size_int = int(round(size_ms))
    if "HOPPINGWINDOW" in sql.upper() and slide_ms:
        slide_int = int(round(slide_ms))
        sql = re.sub(
            r"HOPPINGWINDOW\\([^)]*\\)",
            f"HOPPINGWINDOW(ms, {size_int}, {slide_int})",
            sql,
            flags=re.IGNORECASE,
        )
    elif "TUMBLINGWINDOW" in sql.upper():
        if size_int % 1000 == 0:
            unit = "ss"
            size_val = int(size_int // 1000)
        else:
            unit = "ms"
            size_val = size_int
        sql = re.sub(
            r"TUMBLINGWINDOW\\([^)]*\\)",
            f"TUMBLINGWINDOW({unit}, {size_val})",
            sql,
            flags=re.IGNORECASE,
        )
    obj["sql"] = sql

for action in obj.get("actions", []):
    mqtt = action.get("mqtt")
    if isinstance(mqtt, dict):
        mqtt["server"] = f"tcp://host.docker.internal:{port}"
path.write_text(json.dumps(obj, indent=2, sort_keys=False) + "\n", encoding="utf-8")
PY

# Generate an eKuiper MQTT source config that points to the host broker.
# Note: inside Docker Desktop containers, the host is reachable via host.docker.internal.
#
# This GeoEKuiper fork reads source config from /kuiper/etc/mqtt_source.yaml.
MQTT_YAML_HOST_PATH="${OUTPUT_DIR}/mqtt_source_${QUERY_UPPER}_${MQTT_PORT}.yaml"
cat >"$MQTT_YAML_HOST_PATH" <<EOF
default:
  server: "tcp://host.docker.internal:${MQTT_PORT}"
  qos: 0
EOF

# Clean up any previous container with this name.
docker rm -f "$NAME" >/dev/null 2>&1 || true

echo "[GeoEKuiper] Starting container ${NAME} (image=${IMAGE}, cpus=${CPUS}, mem=${MEM})" >&2

docker run -d \
  --name "$NAME" \
  --cpus="$CPUS" \
  --memory="$MEM" --memory-swap="$MEM" --memory-swappiness=0 \
  -v "${RULES_TMP_DIR}":/rules:ro \
  -v "${MQTT_YAML_HOST_PATH}":/kuiper/etc/mqtt_source.yaml:ro \
  -v "${OUTPUT_DIR}":/kuiper/output \
  --entrypoint /bin/sh \
  "$IMAGE" -c "exec ./bin/kuiperd" >/dev/null

# Give the engine a few seconds to start up.
sleep 5

# Ensure our custom geospatial plugin bundle exists in the image.
if ! docker exec "$NAME" sh -lc 'test -f /kuiper/plugins/functions/geospatial.zip' >/dev/null 2>&1; then
  LOG_PATH="${OUTPUT_DIR}/geoekuiper_${QUERY_UPPER}_container.log"
  docker logs "$NAME" > "$LOG_PATH" 2>&1 || true
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  if [ "${KEEP_BROKER}" != "1" ] && [ "${BROKER_STARTED}" = "1" ]; then
    docker rm -f "${BROKER_NAME}" >/dev/null 2>&1 || true
  fi
  cat <<EOF
{
  "system": "GeoEKuiper",
  "query": "${QUERY_UPPER}",
  "workload": "$(basename "${WORKLOAD}")",
  "status": "setup_failed",
  "error": "missing_geospatial_plugin_zip",
  "hint": "Build the benchmark image: cd GeoEkuiper && docker build -t geoekuiper-sncb:latest -f deploy/docker/Dockerfile . ; then set GEOKUIPER_IMAGE=geoekuiper-sncb:latest",
  "container_log": "${LOG_PATH}"
}
EOF
  exit 0
fi
# Ensure required geospatial UDFs are available (best-effort).
# If using the custom image built from this repo, the plugin zip is bundled at:
#   /kuiper/plugins/functions/geospatial.zip
{
  echo "[setup] ensuring geospatial function plugin is installed"
  docker exec "$NAME" bin/kuiper create plugin function geospatial \
    "{\"file\":\"file:///kuiper/plugins/functions/geospatial.zip\",\"functions\":[\"distanceKm\",\"pointInPolygon\",\"kNNAgg\",\"topKPairs\",\"perDeviceKNN\"]}" || true
} >>"$SETUP_LOG" 2>&1

# Best-effort stream & rule registration; log output to aid debugging.
SETUP_ERROR=""

{
  echo "[setup] creating stream sncb_stream from /rules/q1_stream.sql"
  STREAM_OUT="$(docker exec "$NAME" bin/kuiper create stream -f /rules/q1_stream.sql 2>&1 || true)"
  echo "${STREAM_OUT}"
  if echo "${STREAM_OUT}" | grep -qi "error"; then
    SETUP_ERROR="create_stream_failed"
  fi

  echo "[setup] creating rule ${RULE_ID} from /rules/${RULE_FILE}"
  if [ -z "$SETUP_ERROR" ]; then
    RULE_OUT="$(docker exec "$NAME" bin/kuiper create rule "${RULE_ID}" -f "/rules/${RULE_FILE}" 2>&1 || true)"
    echo "${RULE_OUT}"
    if echo "${RULE_OUT}" | grep -qi "error"; then
      SETUP_ERROR="create_rule_failed"
    fi
  fi

  echo "[setup] rule status (getstatus)"
  if [ -z "$SETUP_ERROR" ]; then
    STATUS_OUT="$(docker exec "$NAME" bin/kuiper getstatus rule "${RULE_ID}" 2>&1 || true)"
    echo "${STATUS_OUT}"
    if ! echo "${STATUS_OUT}" | grep -qi "running"; then
      SETUP_ERROR="rule_not_running"
    fi
  fi

  echo "[setup] show streams"
  docker exec "$NAME" bin/kuiper show streams || true
  echo "[setup] show rules"
  docker exec "$NAME" bin/kuiper show rules || true
} >>"$SETUP_LOG" 2>&1

if [ -n "$SETUP_ERROR" ]; then
  LOG_PATH="${OUTPUT_DIR}/geoekuiper_${QUERY_UPPER}_container.log"
  docker logs "$NAME" > "$LOG_PATH" 2>&1 || true
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  if [ "${KEEP_BROKER}" != "1" ] && [ "${BROKER_STARTED}" = "1" ]; then
    docker rm -f "${BROKER_NAME}" >/dev/null 2>&1 || true
  fi
  cat <<EOF
{
  "system": "GeoEKuiper",
  "query": "${QUERY_UPPER}",
  "workload": "$(basename "${WORKLOAD}")",
  "status": "setup_failed",
  "error": "${SETUP_ERROR}",
  "setup_log": "${SETUP_LOG}",
  "container_log": "${LOG_PATH}"
}
EOF
  exit 0
fi

# Capture rule output from MQTT into the expected output_query*.json file on the host.
OUT_N="$(printf '%s' "${QUERY_UPPER}" | tr -cd '0-9')"
OUT_JSON_HOST="${OUTPUT_DIR}/output_query${OUT_N}.json"
PUBLISH_STATS_HOST="${OUTPUT_DIR}/publish_${QUERY_UPPER}_stats.json"
rm -f "${PUBLISH_STATS_HOST}" >/dev/null 2>&1 || true
CAPTURE_TOPIC=""
case "${QUERY_UPPER}" in
  Q1) CAPTURE_TOPIC="train/brake/alerts" ;;
  Q2) CAPTURE_TOPIC="train/brake/variance" ;;
  Q3) CAPTURE_TOPIC="train/trajectory/global" ;;
  Q4) CAPTURE_TOPIC="train/trajectory/boxed" ;;
  Q5) CAPTURE_TOPIC="train/trajectory/fence" ;;
  Q6) CAPTURE_TOPIC="train/gps/lat_deviation" ;;
  Q7) CAPTURE_TOPIC="train/knn/topk_pairs" ;;
  Q9) CAPTURE_TOPIC="train/knn/per_device" ;;
esac

"${PYTHON_BIN}" -u "${MAIN_ROOT}/edbt_bench/scripts/capture_mqtt_jsonl.py" \
  --host "${MQTT_HOST}" \
  --port "${MQTT_PORT}" \
  --topic "${CAPTURE_TOPIC}" \
  --out "${OUT_JSON_HOST}" \
  --duration "${DURATION}" \
  --flush-seconds 1 \
  >>"$SETUP_LOG" 2>&1 &
CAPTURE_PID=$!

# Start MQTT publisher on the host to replay the SNCB CSV into the sncb_stream topic.
EXTRA_PUB_ARGS=()
if [ -n "${NET_SEED:-}" ]; then EXTRA_PUB_ARGS+=(--seed "${NET_SEED}"); fi
if [ -n "${NET_JITTER_MS:-}" ]; then EXTRA_PUB_ARGS+=(--jitter-ms "${NET_JITTER_MS}"); fi
if [ -n "${NET_BURST_ON_S:-}" ] && [ -n "${NET_BURST_OFF_S:-}" ]; then
  EXTRA_PUB_ARGS+=(--burst-on-s "${NET_BURST_ON_S}" --burst-off-s "${NET_BURST_OFF_S}")
fi
if [ -n "${NET_OUTAGE_EVERY_S:-}" ]; then EXTRA_PUB_ARGS+=(--outage-every-s "${NET_OUTAGE_EVERY_S}"); fi
if [ -n "${NET_OUTAGE_DURATION_S:-}" ]; then EXTRA_PUB_ARGS+=(--outage-duration-s "${NET_OUTAGE_DURATION_S}"); fi
EXTRA_PUB_ARGS+=(--warmup-seconds "${WARMUP_SECONDS:-0}")

"${PYTHON_BIN}" "${MAIN_ROOT}/edbt_bench/scripts/publish_sncb_mqtt.py" \
  --csv "${MAIN_ROOT}/MobilityNebula/Input/selected_columns_df.csv" \
  --topic "sncb/stream" \
  --host "${MQTT_HOST}" \
  --port "${MQTT_PORT}" \
  --duration "${DURATION}" \
  --rate "${RATE}" \
  --rewrite-time-utc rate \
  --time-unit ms \
  "${EXTRA_PUB_ARGS[@]}" \
  --stats-out "${PUBLISH_STATS_HOST}" \
  >>"$SETUP_LOG" 2>&1 &
PUBLISH_PID=$!


# Sample docker stats from the host and emit JSON with CPU/memory metrics.
RUN_JSON="$("${PYTHON_BIN}" - "$NAME" "$QUERY_UPPER" "$WORKLOAD" "$DURATION" << 'PY'
import json
import os
import subprocess
import sys
import time

if len(sys.argv) < 5:
    raise SystemExit(1)

name = sys.argv[1]
query = sys.argv[2]
workload = sys.argv[3]
duration_sec = int(sys.argv[4])

cpu_samples = []
mem_samples = []

for _ in range(duration_sec):
    try:
        out = subprocess.check_output(
            [
                "docker",
                "stats",
                name,
                "--no-stream",
                "--format",
                "{{.CPUPerc}} {{.MemUsage}}",
            ],
            stderr=subprocess.DEVNULL,
        ).decode("utf-8").strip()
    except subprocess.CalledProcessError:
        break

    if not out:
        break

    parts = out.split()
    if not parts:
        break

    cpu_str = parts[0]
    mem_token = parts[1] if len(parts) > 1 else ""
    mem_str = mem_token.split("/")[0]

    try:
        cpu = float(cpu_str.strip("%"))
    except ValueError:
        cpu = 0.0

    used = mem_str.split("/")[0]
    used_lower = used.lower()
    try:
        if used_lower.endswith("gib"):
            mem_mb = float(used[:-3]) * 1024.0
        elif used_lower.endswith("mib"):
            mem_mb = float(used[:-3])
        elif used_lower.endswith("kib"):
            mem_mb = float(used[:-3]) / 1024.0
        elif used_lower.endswith("b"):
            num = used[:-1]
            mem_mb = float(num) / (1024.0 * 1024.0) if num else 0.0
        else:
            mem_mb = float(used)
    except ValueError:
        mem_mb = 0.0

    cpu_samples.append(cpu)
    mem_samples.append(mem_mb)
    time.sleep(1.0)

# Stop the container once sampling is done.
subprocess.run(
    ["docker", "stop", name],
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)

oom_kill = False
try:
    insp = subprocess.check_output(
        [
            "docker",
            "inspect",
            name,
            "--format",
            "{{.State.OOMKilled}}",
        ],
        stderr=subprocess.DEVNULL,
    ).decode("utf-8").strip()
    oom_kill = insp.lower() == "true"
except Exception:
    oom_kill = False

status = "oom_kill" if oom_kill else "unknown"

cpu_avg = sum(cpu_samples) / len(cpu_samples) if cpu_samples else 0.0
cpu_peak = max(cpu_samples) if cpu_samples else 0.0
mem_avg = sum(mem_samples) / len(mem_samples) if mem_samples else 0.0
mem_peak = max(mem_samples) if mem_samples else 0.0

result = {
    "system": "GeoEKuiper",
    "query": query,
    "workload": os.path.basename(workload),
    "status": status,
    "output_throughput_eps": 0.0,
    "latency_p50_ms": 0.0,
    "cpu_avg_pct": cpu_avg,
    "cpu_peak_pct": cpu_peak,
    "mem_avg_mb": mem_avg,
    "mem_peak_mb": mem_peak,
}

print(json.dumps(result))
PY
)"

# Capture container logs for debugging.
LOG_PATH="${OUTPUT_DIR}/geoekuiper_${QUERY_UPPER}_container.log"
docker logs "$NAME" > "$LOG_PATH" 2>&1 || true

# Ensure the host-side publisher is stopped.
if [ -n "${PUBLISH_PID:-}" ]; then
  kill "${PUBLISH_PID}" >/dev/null 2>&1 || true
fi

if [ -n "${CAPTURE_PID:-}" ]; then
  kill "${CAPTURE_PID}" >/dev/null 2>&1 || true
fi

# Summarize throughput + Karimov-style event-time latency from the captured MQTT outputs.
FINAL_JSON="$("${PYTHON_BIN}" - "${RUN_JSON}" "${QUERY_UPPER}" "${OUT_JSON_HOST}" "${PUBLISH_STATS_HOST}" <<'PY'
import csv
import json
import os
import sys
from pathlib import Path

run = json.loads(sys.argv[1])
query = sys.argv[2]
out_json = Path(sys.argv[3])
pub_stats = Path(sys.argv[4])

try:
    # This runs via `python3 -` (stdin), so __file__ may be unset.
    repo_root = Path.cwd().resolve()
    sys.path.insert(0, str(repo_root / "edbt_bench" / "scripts"))
    from summarize_geoekuiper_stream import _json_to_csv  # type: ignore

    scripts_dir = repo_root / "MobilityNebula" / "scripts"
    sys.path.insert(0, str(scripts_dir))
    from edbt_collect_metrics import collect_metrics  # type: ignore
except Exception as exc:
    out = {
        "system": "GeoEKuiper",
        "query": query,
        "status": "error",
        "error": f"metrics_import_failed:{type(exc).__name__}:{exc}",
        "output_path": str(out_json),
        "input_throughput_eps": 0.0,
        "output_throughput_eps": 0.0,
        "latency_p50_ms": 0.0,
        "latency_p95_ms": 0.0,
        "cpu_avg_pct": float(run.get("cpu_avg_pct") or 0.0),
        "cpu_peak_pct": float(run.get("cpu_peak_pct") or 0.0),
        "mem_avg_mb": float(run.get("mem_avg_mb") or 0.0),
        "mem_peak_mb": float(run.get("mem_peak_mb") or 0.0),
    }
    print(json.dumps(out))
    raise SystemExit(0)

tmp_csv = out_json.parent / "_csv_tmp" / f"{query}.csv"
_json_to_csv(out_json, tmp_csv, start_field="start", end_field="win_end")

w_s = float(os.environ.get("WARMUP_SECONDS", "0") or 0.0)
measure_s = float(os.environ.get("MEASURE_SECONDS", "0") or 0.0)
metrics_run_seconds = measure_s if measure_s > 0 else None
min_emit_ms = None

driver_eps = 0.0
proc_p50 = 0.0
proc_p95 = 0.0
if pub_stats.is_file():
    try:
        d = json.loads(pub_stats.read_text(encoding="utf-8")) or {}
        driver_eps = float(d.get("achieved_rows_per_sec_after_warmup") or 0.0) if w_s > 0 else float(d.get("achieved_rows_per_sec") or 0.0)
        if w_s > 0:
            start_ms = int(d.get("stream_start_wall_ms") or 0)
            if start_ms > 0:
                min_emit_ms = start_ms + int(w_s * 1000.0)
        send_map_raw = d.get("window_end_last_send_wall_ms") or {}
        send_map = {}
        if isinstance(send_map_raw, dict):
            for k, v in send_map_raw.items():
                try:
                    send_map[int(k)] = int(v)
                except Exception:
                    pass
        if tmp_csv.is_file() and send_map:
            lats = []
            with tmp_csv.open("r", encoding="utf-8", newline="") as f:
                reader = csv.reader(f)
                for row in reader:
                    if not row or len(row) < 3:
                        continue
                    try:
                        end_ms = int(float(row[1]))
                        emit_ms = int(float(row[2]))
                    except Exception:
                        continue
                    if min_emit_ms is not None and emit_ms < int(min_emit_ms):
                        continue
                    send_ms = send_map.get(int(end_ms))
                    if send_ms is None or int(send_ms) <= 0:
                        continue
                    lats.append(float(max(0, emit_ms - int(send_ms))))
            if lats:
                lats.sort()
                def pct(p):
                    idx = int(round((len(lats) - 1) * p))
                    idx = max(0, min(idx, len(lats) - 1))
                    return float(lats[idx])
                proc_p50 = pct(0.50)
                proc_p95 = pct(0.95)
    except Exception:
        driver_eps = 0.0

metrics = collect_metrics(
    input_csv=tmp_csv,
    start_col=0,
    end_col=1,
    emit_col=2,
    run_seconds=metrics_run_seconds,
    query_name=f"{query}-stream",
    min_emit_ms=min_emit_ms,
)

status = run.get("status", "unknown")
if metrics.get("has_data") and int(metrics.get("num_rows") or 0) > 0:
    status = "PASS" if status != "oom_kill" else "oom_kill"
else:
    status = "oom_kill" if status == "oom_kill" else "timeout"

result = {
    "system": "GeoEKuiper",
    "query": query,
    "status": status,
    "output_path": str(out_json),
    "input_throughput_eps": driver_eps,
    "output_throughput_eps": float(metrics.get("throughput_rows_per_sec") or 0.0),
    "latency_p50_ms": float((metrics.get("latency_ms") or {}).get("p50_total") or 0.0),
    "latency_p95_ms": float((metrics.get("latency_ms") or {}).get("p95_total") or 0.0),
    "proc_latency_p50_ms": float(proc_p50 or 0.0),
    "proc_latency_p95_ms": float(proc_p95 or 0.0),
    "cpu_avg_pct": float(run.get("cpu_avg_pct") or 0.0),
    "cpu_peak_pct": float(run.get("cpu_peak_pct") or 0.0),
    "mem_avg_mb": float(run.get("mem_avg_mb") or 0.0),
    "mem_peak_mb": float(run.get("mem_peak_mb") or 0.0),
}
print(json.dumps(result))
PY
)"

# Remove container after metrics have been collected.
if [ "${KEEP_CONTAINER:-0}" != "1" ]; then
  docker rm -f "$NAME" >/dev/null 2>&1 || true
fi

if [ "${KEEP_BROKER:-0}" != "1" ] && [ "${BROKER_STARTED}" = "1" ]; then
  docker rm -f "${BROKER_NAME}" >/dev/null 2>&1 || true
fi

printf '%s\n' "${FINAL_JSON}"
