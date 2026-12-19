#!/usr/bin/env bash
#=================================================
# https://github.com/iflyelf/jumpbox
# 同步 Dockerfile 中 K8s / GitOps 工具版本号（GitHub API / 官方 stable 通道最新稳定版）
#
# 纳入自动更新:
#   KUBECTL_VERSION    <- dl.k8s.io/release/stable.txt
#   HELM_VERSION       <- helm/helm GitHub Latest Release
#   HELMFILE_VERSION   <- helmfile/helmfile GitHub Latest Release
#   HELM_DIFF_VERSION  <- databus23/helm-diff GitHub Latest Release
#
# 不纳入自动更新:
#   MYSQL_PXB_MAJOR / PG_MAJOR  主版本需与目标数据库集群对齐，人工调整
#   Ansible                     构建时通过 pip 安装最新版
#
# 用法:
#   GH_TOKEN=xxx bash docker-image/scripts/update-version.sh
#
# 在 GitHub Actions 中会额外写入 $GITHUB_ENV:
#   CHANGED=0|1        是否有改动
#   SUMMARY=...        改动摘要(用于 commit message)
#=================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOCKERFILE="${DOCKERFILE:-${SCRIPT_DIR}/../Dockerfile}"
GH_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

# ---------- 稳定版过滤 ----------
is_stable() {
    echo "$1" | grep -qivE '(rc|beta|alpha|test|dev|preview|snapshot|nightly|-pre|m[0-9])'
}

# ---------- HTTP 抓取 ----------
fetch() {
    curl -fsSL --connect-timeout 20 --max-time 60 "$1"
}

# ---------- GitHub API 请求（带 token 提高限额） ----------
gh_api() {
    if [ -n "${GH_TOKEN:-}" ]; then
        fetch_auth() {
            curl -fsSL --connect-timeout 20 --max-time 60 \
                -H "Authorization: Bearer ${GH_TOKEN}" \
                -H "Accept: application/vnd.github+json" "$1"
        }
        fetch_auth "$1"
    else
        curl -fsSL --connect-timeout 20 --max-time 60 \
            -H "Accept: application/vnd.github+json" "$1"
    fi
}

# ---------- 读取 Dockerfile 中的 ARG 默认值 ----------
arg_value() {
    grep -oP "^\s*ARG\s+$1=\K.*" "$DOCKERFILE" | head -1 || true
}

# ---------- 语义化版本比较: 若 $1 > $2 返回 0 ----------
version_gt() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]
}

# ---------- 更新 Dockerfile 中的 ARG 值 ----------
set_arg() {
    local key="$1" new="$2"
    python3 - "$DOCKERFILE" "$key" "$new" <<'PY'
import sys, re
path, key, new = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path).readlines()
pat = re.compile(r'^(\s*ARG\s+' + re.escape(key) + r'=)(\S*)(\s*)$')
for i, line in enumerate(lines):
    m = pat.match(line.rstrip('\n'))
    if m:
        lines[i] = m.group(1) + new + m.group(3) + '\n'
        open(path, 'w').writelines(lines)
        sys.exit(0)
sys.exit(1)
PY
}

# ---------- 取 GitHub 仓库最新稳定版本(去掉前缀 v) ----------
gh_latest_stable() {
    local repo="$1" out
    out=$({ gh_api "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null || true; } \
        | { jq -r '.tag_name // empty' 2>/dev/null || true; } \
        | sed 's/^v//' \
        | { while read -r t; do is_stable "$t" && echo "$t"; done; } \
        | grep -E '^[0-9]+(\.[0-9]+)+$' \
        | sort -V | tail -1 || true)
    echo "${out}"
}

# ---------- 取 kubectl 官方 stable 版本 ----------
kubectl_latest_stable() {
    fetch "https://dl.k8s.io/release/stable.txt" 2>/dev/null \
        | tr -d ' \r\n' | sed 's/^v//' \
        | { while read -r t; do is_stable "$t" && echo "$t"; done; } \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | tail -1 || true
}

CHANGED=0
SUMMARY=""

update_var() {
    local key="$1" new="$2"
    local old
    old="$(arg_value "${key}")"
    if [ -z "${new}" ]; then
        echo "⚠️  未能获取 ${key} 最新版本，保留当前值: ${old}"
        return 0
    fi
    if [ -z "${old}" ]; then
        echo "⚠️  Dockerfile 中未找到 ARG ${key}，跳过"
        return 0
    fi
    if [ "${old}" = "${new}" ]; then
        echo "✅ ${key}: 已是最新 (${old})"
        return 0
    fi
    if version_gt "${old}" "${new}"; then
        echo "⚠️  ${key}: 当前 ${old} 高于远端 ${new}，跳过（避免降级）"
        return 0
    fi
    set_arg "${key}" "${new}"
    echo "🔄 ${key}: ${old} -> ${new}"
    CHANGED=1
    SUMMARY="${SUMMARY} ${key}:${old}→${new}"
}

[ -f "${DOCKERFILE}" ] || { echo "❌ 找不到 Dockerfile: ${DOCKERFILE}"; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "❌ 缺少 curl"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "❌ 缺少 jq"; exit 1; }

update_var KUBECTL_VERSION "$(kubectl_latest_stable || true)"
update_var HELM_VERSION "$(gh_latest_stable helm/helm || true)"
update_var HELMFILE_VERSION "$(gh_latest_stable helmfile/helmfile || true)"
update_var HELM_DIFF_VERSION "$(gh_latest_stable databus23/helm-diff || true)"

if [ -n "${GITHUB_ENV:-}" ]; then
    {
        echo "CHANGED=${CHANGED}"
        echo "SUMMARY=${SUMMARY}"
    } >> "${GITHUB_ENV}"
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
        echo "changed=${CHANGED}"
        echo "summary=${SUMMARY}"
    } >> "${GITHUB_OUTPUT}"
fi

if [ "${CHANGED}" = "1" ]; then
    echo "✅ 版本号更新完成:${SUMMARY}"
else
    echo "✅ 所有版本号均为最新，无需修改"
fi
