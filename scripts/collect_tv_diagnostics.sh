#!/bin/sh
set -eu

TV_IP=${1:?用法：$0 电视IP [输出目录] [采集秒数] [间隔秒数]}
OUTPUT_DIR=${2:-"diagnostics-${TV_IP}-$(date +%Y%m%d-%H%M%S)"}
DURATION_SECONDS=${3:-120}
INTERVAL_SECONDS=${4:-3}
BASE_URL="http://${TV_IP}:10381"

mkdir -p "$OUTPUT_DIR"

fetch() {
  endpoint=$1
  output=$2
  if curl -fsS --connect-timeout 2 --max-time 8 "${BASE_URL}${endpoint}" > "${OUTPUT_DIR}/${output}"; then
    return 0
  fi
  # 电视端口可能因播放器重启短暂不可用；保留失败点并继续采集，
  # 避免一次网络抖动让整晚的诊断任务提前退出。
  printf '{"ok":false,"endpoint":"%s","error":"request_failed"}\n' "$endpoint" > "${OUTPUT_DIR}/${output}"
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$endpoint" >> "${OUTPUT_DIR}/request-failures.log"
  return 1
}

fetch /api/status status.json || true
fetch /api/debug/diagnosis diagnosis-initial.json || true
fetch /api/debug/player/metrics metrics-initial.json || true
fetch /api/debug/tv tv-initial.json || true
fetch /api/logs.txt logs-initial.txt || true

end_time=$(( $(date +%s) + DURATION_SECONDS ))
while [ "$(date +%s)" -lt "$end_time" ]; do
  timestamp=$(date +%Y%m%d-%H%M%S)
  fetch /api/debug/diagnosis "diagnosis-${timestamp}.json" || true
  fetch /api/debug/player/metrics "metrics-${timestamp}.json" || true
  sleep "$INTERVAL_SECONDS"
done

fetch /api/logs.txt logs-final.txt || true
fetch '/api/debug/deep?limit=100' deep-final.json || true
echo "诊断采集完成：${OUTPUT_DIR}"
