#!/usr/bin/env bash
# Jumpbox Chart 自动更新脚本
# 说明：主 Chart（jumpbox）为本地自定义 Chart（源码在 templates/jumpbox）。
#   - 默认：重新打包 templates/jumpbox 到 charts/
#   - --version <x.y.z>：更新 Chart 版本号并重新打包，同时同步 _base.yaml.gotmpl
#   - --from-url <url>：从指定 URL 下载 Chart 包（默认经代理加速，失败回退直连）
#   - --dry-run / --keep-old / --no-proxy
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHARTS_DIR="${SCRIPT_DIR}/charts"
VALUES_FILE="${SCRIPT_DIR}/values/_base.yaml.gotmpl"
SRC_CHART="${SCRIPT_DIR}/templates/jumpbox"
CHART_NAME="jumpbox"
CHART_VERSION_KEY="chartVersion"

PROXY_DOWN="https://down.xiaonuo.live?url="
USE_PROXY=1

DRY_RUN=0
KEEP_OLD=0
TARGET_VERSION=""
FROM_URL=""
LOCAL_ONLY=0

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()    { echo -e "${BLUE}ℹ️  $*${NC}"; }
log_success() { echo -e "${GREEN}✅ $*${NC}"; }
log_warn()    { echo -e "${YELLOW}⚠️  $*${NC}"; }
log_error()   { echo -e "${RED}❌ $*${NC}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --keep-old) KEEP_OLD=1 ;;
    --no-proxy) USE_PROXY=0 ;;
    --local|--offline) LOCAL_ONLY=1 ;;
    --version=*) TARGET_VERSION="${1#*=}" ;;
    --version) shift; TARGET_VERSION="${1:-}" ;;
    --from-url=*) FROM_URL="${1#*=}" ;;
    --from-url) shift; FROM_URL="${1:-}" ;;
    -h|--help)
      cat <<EOF
用法: bash update-charts.sh [选项]
  --dry-run            仅检查并打印将执行的操作，不修改文件
  --keep-old           保留旧版本 tgz
  --version <x.y.z>    指定 Chart 版本（更新 Chart.yaml 与 _base.yaml.gotmpl 并重新打包）
  --from-url <url>     从 URL 下载 Chart 包（默认经代理加速，失败回退直连）
  --no-proxy           禁用下载代理
  --local, --offline   仅本地重新打包（默认行为，不联网）
EOF
      exit 0 ;;
    *) echo "未知参数: $1（使用 --help 查看帮助）"; exit 1 ;;
  esac
  shift
done

check_dependencies() {
  command -v helm >/dev/null 2>&1 || { log_error "缺少 helm"; exit 1; }
  command -v python3 >/dev/null 2>&1 || { log_error "缺少 python3"; exit 1; }
  python3 -c "import yaml" 2>/dev/null || { log_error "缺少 pyyaml"; exit 1; }
}

download_file() {
  local url="$1" output="$2" desc="${3:-文件}"
  log_info "下载 ${desc}: ${url}"
  if [ "${USE_PROXY}" -eq 1 ]; then
    if curl -fsSL --connect-timeout 30 --max-time 300 "${PROXY_DOWN}${url}" -o "${output}"; then
      log_success "  经代理下载完成: ${output}"
      return 0
    fi
    log_warn "  代理下载失败，回退直连..."
  fi
  if curl -fsSL --connect-timeout 30 --max-time 300 "${url}" -o "${output}"; then
    log_success "  直连下载完成: ${output}"
    return 0
  fi
  log_error "  下载失败: ${url}"
  return 1
}

update_base_value() {
  local new_value="$1"
  python3 - "${VALUES_FILE}" "${CHART_VERSION_KEY}" "${new_value}" <<'PY'
import sys, re
path, key, new = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path).readlines()
pat = re.compile(r'^(\s*' + re.escape(key) + r'\s*:\s*[\'"]?\{\{\s*env\s+"[^"]+"\s*\|\s*default\s+")([^"]*)("\s*\}\}[\'"]?\s*)$')
for i, line in enumerate(lines):
    m = pat.match(line)
    if m:
        old = m.group(2)
        if old == new:
            print(f"SKIP|{old}")
        else:
            lines[i] = m.group(1) + new + m.group(3)
            open(path, 'w').writelines(lines)
            print(f"UPDATED|{old}|{new}")
        sys.exit(0)
print("NOTFOUND")
PY
}

cleanup_old_charts() {
  local latest="$1"
  ( cd "${CHARTS_DIR}" || exit 0
    for f in "${CHART_NAME}-"*.tgz; do
      [ -f "${f}" ] || continue
      [ "${f}" = "${latest}" ] && continue
      if [ "${KEEP_OLD}" -eq 0 ]; then
        log_warn "删除旧版本: ${f}"
        rm -f "${f}"
      else
        log_info "保留旧版本: ${f}"
      fi
    done
  )
}

main() {
  check_dependencies
  [ -f "${VALUES_FILE}" ] || { log_error "缺少 ${VALUES_FILE}"; exit 1; }
  mkdir -p "${CHARTS_DIR}"

  if [ -n "${FROM_URL}" ]; then
    local tmp
    tmp=$(mktemp -d)
    trap 'rm -rf "${tmp}"' EXIT
    if [ "${DRY_RUN}" -eq 1 ]; then
      log_info "[dry-run] 将下载 Chart 包: ${FROM_URL}"
      exit 0
    fi
    local dl="${tmp}/chart.tgz"
    download_file "${FROM_URL}" "${dl}" "外部 Chart 包"
    local ver
    ver=$(helm show chart "${dl}" | python3 -c 'import sys,yaml; print(yaml.safe_load(sys.stdin)["version"])')
    local target="${CHARTS_DIR}/${CHART_NAME}-${ver}.tgz"
    cp "${dl}" "${target}"
    log_success "已保存: ${target}"
    local res
    res=$(update_base_value "${ver}")
    log_info "  chartVersion 更新结果: ${res}"
    cleanup_old_charts "$(basename "${target}")"
    exit 0
  fi

  [ -f "${SRC_CHART}/Chart.yaml" ] || { log_error "缺少 Chart 源码: ${SRC_CHART}"; exit 1; }
  local ver
  if [ -n "${TARGET_VERSION}" ]; then
    ver="${TARGET_VERSION}"
  else
    ver=$(python3 -c "import yaml; print(yaml.safe_load(open('${SRC_CHART}/Chart.yaml'))['version'])")
  fi
  local target="${CHARTS_DIR}/${CHART_NAME}-${ver}.tgz"

  log_info "Chart: ${CHART_NAME}  目标版本: ${ver}"
  if [ "${DRY_RUN}" -eq 1 ]; then
    log_warn "[dry-run] 将更新 Chart.yaml 版本、打包到 ${target} 并同步 ${VALUES_FILE}"
    exit 0
  fi

  if [ -n "${TARGET_VERSION}" ]; then
    python3 - "${SRC_CHART}/Chart.yaml" "${TARGET_VERSION}" <<'PY'
import sys, yaml
path, ver = sys.argv[1], sys.argv[2]
d = yaml.safe_load(open(path))
d['version'] = ver
yaml.safe_dump(d, open(path, 'w'), allow_unicode=True, sort_keys=False)
PY
    local res
    res=$(update_base_value "${ver}")
    log_info "  chartVersion 更新结果: ${res}"
  fi

  cp "${VALUES_FILE}" "${VALUES_FILE}.bak.$(date +%Y%m%d_%H%M%S)"
  helm package "${SRC_CHART}" -d "${CHARTS_DIR}" >/dev/null
  log_success "已打包: ${target}"
  cleanup_old_charts "$(basename "${target}")"
  log_success "更新完成，请执行：helmfile -f helmfile.yaml.gotmpl diff && helmfile -f helmfile.yaml.gotmpl sync"
}

main "$@"
