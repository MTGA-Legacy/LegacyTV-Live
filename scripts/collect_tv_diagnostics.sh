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
  curl -fsS --connect-timeout 2 --max-time 8 "${BASE_URL}${endpoint}" > "${OUTPUT_DIR}/${output}"
}

fetch /api/status status.json
fetch /api/debug/diagnosis diagnosis-initial.json
fetch /api/debug/player/metrics metrics-initial.json
fetch /api/debug/tv tv-initial.json
fetch /api/logs.txt logs-initial.txt

end_time=$(( $(date +%s) + DURATION_SECONDS ))
while [ "$(date +%s)" -lt "$end_time" ]; do
  timestamp=$(date +%Y%m%d-%H%M%S)
  curl -fsS --connect-timeout 2 --max-time 8 "${BASE_URL}/api/debug/diagnosis" > "${OUTPUT_DIR}/diagnosis-${timestamp}.json"
  curl -fsS --connect-timeout 2 --max-time 8 "${BASE_URL}/api/debug/player/metrics" > "${OUTPUT_DIR}/metrics-${timestamp}.json"
  sleep "$INTERVAL_SECONDS"
done

fetch /api/logs.txt logs-final.txt
fetch /api/debug/deep?limit=100 deep-final.json
echo "诊断采集完成：${OUTPUT_DIR}"
