#!/usr/bin/env bash
# 通过 mihomo 拉取订阅、启动本地代理并探测可用节点。
# 环境变量:
#   PROXY_SUBSCRIPTION_URL  订阅链接（必填才启用）
#   PROXY_TEST_URL          探测目标，默认 https://www.google.com/generate_204
#   PROXY_REQUIRED          true 时探测失败则退出 1
#   PROXY_PORT              本地 mixed-port，默认 7890
#   PROXY_TARGET_URL        选节点时实测的目标页，默认 https://agentrouter.org/login
#                           （url-test 只测 Google 延迟，选出的节点可能被目标站挡；
#                            这里逐个节点实测目标页，选第一个能正常打开的）

set -euo pipefail

if [[ -z "${PROXY_SUBSCRIPTION_URL:-}" ]]; then
	echo "[INFO] PROXY_SUBSCRIPTION_URL not set, skip proxy setup"
	exit 0
fi

PROXY_DIR="${RUNNER_TEMP:-/tmp}/checkin-proxy"
PROXY_PORT="${PROXY_PORT:-7890}"
PROXY_TEST_URL="${PROXY_TEST_URL:-https://www.google.com/generate_204}"
MIHOMO_VERSION="${MIHOMO_VERSION:-v1.19.0}"
PROXY_REQUIRED="${PROXY_REQUIRED:-false}"
PROXY_TARGET_URL="${PROXY_TARGET_URL:-https://agentrouter.org/login}"
CONTROLLER_PORT="${CONTROLLER_PORT:-9090}"

mkdir -p "${PROXY_DIR}"
cd "${PROXY_DIR}"

echo "[INFO] Downloading mihomo ${MIHOMO_VERSION}..."
ARCHIVE="mihomo-linux-amd64-${MIHOMO_VERSION}.gz"
if ! curl --retry 3 --retry-delay 5 --retry-all-errors -fsSL -o "${ARCHIVE}" \
	"https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VERSION}/${ARCHIVE}"; then
	echo "[WARN] Failed to download mihomo ${MIHOMO_VERSION}, skip proxy setup"
	if [[ "${PROXY_REQUIRED}" == "true" ]]; then
		exit 1
	fi
	exit 0
fi
gunzip -f "${ARCHIVE}"
chmod +x "mihomo-linux-amd64-${MIHOMO_VERSION}"
MIHOMO_BIN="${PROXY_DIR}/mihomo-linux-amd64-${MIHOMO_VERSION}"

cat > config.yaml <<EOF
mixed-port: ${PROXY_PORT}
external-controller: 127.0.0.1:${CONTROLLER_PORT}
allow-lan: false
ipv6: false
mode: rule
log-level: warning
unified-delay: true

proxy-providers:
  subscription:
    type: http
    url: "${PROXY_SUBSCRIPTION_URL}"
    interval: 3600
    path: ./subscription.yaml
    health-check:
      enable: true
      interval: 300
      url: https://www.gstatic.com/generate_204

proxy-groups:
  - name: CHECKIN
    type: select
    use:
      - subscription

rules:
  - MATCH,CHECKIN
EOF

echo "[INFO] Starting mihomo on 127.0.0.1:${PROXY_PORT}..."
nohup "${MIHOMO_BIN}" -d "${PROXY_DIR}" -f config.yaml > mihomo.log 2>&1 &
echo $! > mihomo.pid

PROXY_URL="http://127.0.0.1:${PROXY_PORT}"
READY=false
for attempt in $(seq 1 45); do
	if curl -fsS -x "${PROXY_URL}" --max-time 20 "${PROXY_TEST_URL}" -o /dev/null 2>/dev/null; then
		READY=true
		break
	fi
	echo "[INFO] Waiting for proxy health check (${attempt}/45)..."
	sleep 2
done

if [[ "${READY}" != "true" ]]; then
	echo "[FAILED] Proxy health check failed for ${PROXY_TEST_URL}"
	tail -n 30 mihomo.log || true
	if [[ -f mihomo.pid ]]; then
		kill "$(cat mihomo.pid)" 2>/dev/null || true
	fi
	if [[ "${PROXY_REQUIRED}" == "true" ]]; then
		exit 1
	fi
	exit 0
fi

# 逐个节点实测目标页，选第一个能正常打开的（不打印节点名，日志是公开的）
echo "[INFO] Probing nodes against ${PROXY_TARGET_URL} ..."
python3 - "${CONTROLLER_PORT}" > nodes.txt <<'PYEOF2'
import json, sys, urllib.request
port = sys.argv[1]
with urllib.request.urlopen(f"http://127.0.0.1:{port}/proxies/CHECKIN", timeout=10) as r:
    data = json.load(r)
for name in data.get("all", []):
    print(name)
PYEOF2
NODE_TOTAL=$(wc -l < nodes.txt)
echo "[INFO] ${NODE_TOTAL} node(s) in subscription"
SELECTED=""
FALLBACK=""
INDEX=0
while IFS= read -r NODE; do
	INDEX=$((INDEX + 1))
	if [[ ${INDEX} -gt 25 ]]; then
		echo "[INFO] Probe limit reached (25 nodes)"
		break
	fi
	python3 - "${CONTROLLER_PORT}" "${NODE}" <<'PYEOF2'
import json, sys, urllib.request
port, name = sys.argv[1], sys.argv[2]
req = urllib.request.Request(
    f"http://127.0.0.1:{port}/proxies/CHECKIN",
    data=json.dumps({"name": name}).encode(),
    method="PUT",
    headers={"Content-Type": "application/json"},
)
urllib.request.urlopen(req, timeout=10).read()
PYEOF2
	CODE=$(curl -s -o target_body.html -w '%{http_code}' -x "${PROXY_URL}" --max-time 12 \
		-A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" \
		"${PROXY_TARGET_URL}" || echo "000")
	echo "[INFO] node #${INDEX}: target HTTP ${CODE}"
	if [[ "${CODE}" == "200" ]] && ! grep -qiE 'Just a moment|请进行验证|verify you are human|Access denied' target_body.html; then
		SELECTED="${NODE}"
		echo "[SUCCESS] node #${INDEX} opens target page, selected"
		break
	fi
	if [[ -z "${FALLBACK}" && "${CODE}" != "000" ]]; then
		FALLBACK="${NODE}"
	fi
done < nodes.txt
if [[ -z "${SELECTED}" ]]; then
	echo "[WARN] No node opened target page cleanly; falling back to first responding node"
	if [[ -n "${FALLBACK}" ]]; then
		python3 - "${CONTROLLER_PORT}" "${FALLBACK}" <<'PYEOF2'
import json, sys, urllib.request
port, name = sys.argv[1], sys.argv[2]
req = urllib.request.Request(
    f"http://127.0.0.1:{port}/proxies/CHECKIN",
    data=json.dumps({"name": name}).encode(),
    method="PUT",
    headers={"Content-Type": "application/json"},
)
urllib.request.urlopen(req, timeout=10).read()
PYEOF2
	fi
fi

echo "[SUCCESS] Proxy is ready: ${PROXY_URL}"
echo "[INFO] Proxy is scoped to CHECKIN_PROXY_URL (browser/python only, not global HTTP_PROXY)"
if [[ -n "${GITHUB_ENV:-}" ]]; then
	echo "CHECKIN_PROXY_URL=${PROXY_URL}" >> "${GITHUB_ENV}"
fi
