#!/bin/bash

set -Eeuo pipefail

# 获取脚本真实物理路径并进入脚本所在目录。
# 这样无论从宿主机哪个目录调用 deploy.sh，相对环境文件和 Compose 文件都不会失效。
SCRIPT_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
    SCRIPT_RESOLVED="$(readlink -f -- "$SCRIPT_PATH" 2>/dev/null || true)"
fi
if [ -n "${SCRIPT_RESOLVED:-}" ]; then
    SCRIPT_DIR="$(cd -P -- "$(dirname -- "$SCRIPT_RESOLVED")" && pwd)"
else
    SCRIPT_DIR="$(cd -P -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
fi
cd "$SCRIPT_DIR"

# --- 路径配置 ---
# 基础和自定义配置分别对应仓库默认值和当前服务器覆盖值。
BASE_ENV="./default.env"
EXTRA_ENV="./conf/default/docker.env"
BASE_COMPOSE="./docker-compose.yml"
EXTRA_COMPOSE="./conf/default/docker-compose.yml"

PARAMS=()

# Docker 和 Compose Plugin 缺失时，提前给出明确错误，避免留下模糊的命令未找到信息。
if ! command -v docker >/dev/null 2>&1; then
    echo "Error: docker command not found." >&2
    exit 127
fi
if ! docker compose version >/dev/null 2>&1; then
    echo "Error: docker compose plugin is unavailable." >&2
    exit 127
fi

# --- 1. 处理环境变量文件 (注意顺序：后加载的覆盖先加载的) ---
# 先加载根目录默认环境文件；每个 --env-file 单独传给 Compose，不通过 source 执行 shell 内容。
# 后面的文件覆盖相同变量，是 Compose 多 env-file 的正常优先级行为。
if [ -f "$BASE_ENV" ]; then
    PARAMS+=(--env-file "$BASE_ENV")
fi

# 再加载自定义环境 .env (如果有的话，它会覆盖 BASE_ENV 中的同名变量)
if [ -f "$EXTRA_ENV" ]; then
    PARAMS+=(--env-file "$EXTRA_ENV")
fi

# --- 2. 处理 Compose 文件合并 ---
# 自定义 Compose 文件会覆盖基础文件中的同名服务字段，按 Docker Compose merge rules 合并。
if [ -f "$EXTRA_COMPOSE" ]; then
    PARAMS+=(-f "$BASE_COMPOSE" -f "$EXTRA_COMPOSE")
else
    PARAMS+=(-f "$BASE_COMPOSE")
fi

# 输出最终参数。使用 %q 保证参数含空格或特殊字符时日志仍可读且不歧义。
printf 'Executing: docker compose' >&2
printf ' %q' "${PARAMS[@]}" >&2
printf ' %q' "$@" >&2
printf '\n' >&2

# --- 3. 执行 ---
# exec 让 Docker Compose 接管脚本进程；容器启动、停止和信号处理都由它直接承接。
exec docker compose "${PARAMS[@]}" "$@"