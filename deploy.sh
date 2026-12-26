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
    echo "错误：未找到 docker 命令。" >&2
    exit 127
fi
if ! docker compose version >/dev/null 2>&1; then
    echo "错误：docker compose 插件不可用。" >&2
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
printf '执行命令：docker compose' >&2
printf ' %q' "${PARAMS[@]}" >&2
printf ' %q' "$@" >&2
printf '\n' >&2

# --- 3. ag 的 geodata 预处理 ---
# 镜像内的 geodata 由热重载更新；若挂载了宿主机目录，重建容器前先把缺失文件落到宿主机，避免切换镜像后丢失。
GEO_SERVICE="ag"
GEO_TARGET="/usr/local/share/xray"
GEO_OWNER="65532:65532"

# 同步 ag 的 geodata：目录已存在则只修正属主；不存在则从镜像复制全部文件到宿主机目录。
sync_geodata() {
    local info image src owner tmp_ctr

    # 从 Compose 解析后的最终配置读取 ag 的镜像和 geodata 挂载的宿主机路径；未挂载则直接返回。
    # 内嵌的 python3 从 JSON 中查找 ag 的 bind 挂载，输出「镜像 宿主机路径」；找不到时输出为空。
    info="$(docker compose "${PARAMS[@]}" config --format json | python3 -c '
import json, sys
svc = json.load(sys.stdin).get("services", {}).get("'"$GEO_SERVICE"'")
if not svc:
    sys.exit(0)
for v in svc.get("volumes", []):
    if v.get("type") == "bind" and v.get("target") == "'"$GEO_TARGET"'":
        print(svc.get("image", ""), v["source"])
        break
')"
    if [ -z "$info" ]; then
        return 0
    fi
    read -r image src <<< "$info"

    # 宿主机目录已存在时，容器可能正在该目录内生成临时文件，因此不复制任何内容，只检查并修正属主。
    if [ -d "$src" ]; then
        owner="$(ls -ldn "$src" | awk '{print $3":"$4}')"
        if [ "$owner" != "$GEO_OWNER" ]; then
            echo "修正 geodata 目录属主：$src（$owner -> $GEO_OWNER）" >&2
            chown -R "$GEO_OWNER" "$src"
        fi
        return 0
    fi

    echo "同步 geodata：$GEO_SERVICE:$GEO_TARGET -> $src" >&2
    mkdir -p "$src"

    # 用镜像创建临时容器（只 create 不 start，避免执行 xray），把 geodata 目录下的全部文件复制到宿主机。
    # 镜像不在本地时先拉取；docker cp 的源路径末尾加 /. 表示复制目录内的全部内容。
    docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image" >&2
    tmp_ctr="$(docker create "$image")"
    if docker cp "$tmp_ctr:$GEO_TARGET/." "$src/" >&2; then
        echo "  已从 $GEO_TARGET 复制全部文件" >&2
    else
        echo "警告：镜像 $image 中没有 $GEO_TARGET，跳过复制 geodata。" >&2
    fi
    # 复制完成后删除临时容器，无论复制是否成功。
    docker rm "$tmp_ctr" >/dev/null

    # 热重载需要在该目录内创建临时文件并替换，目录必须对容器内的 nonroot 用户可写。
    chown -R "$GEO_OWNER" "$src"
}

# 只有会创建或启动容器的子命令才同步；指定了服务名时必须包含 ag，未指定服务名时 Compose 作用于全部服务，同样包含 ag。
GEO_SUBCMD_TRIGGER=0
case "${1:-}" in
    up|create|start|restart|run)
        GEO_SERVICE_ARGS=0
        GEO_HIT_AG=0
        # 统计服务名参数：跳过 -d 等以 - 开头的选项，记录是否包含 ag。
        for arg in "${@:2}"; do
            case "$arg" in
                -*) continue ;;
            esac
            GEO_SERVICE_ARGS=$((GEO_SERVICE_ARGS + 1))
            if [ "$arg" = "$GEO_SERVICE" ]; then
                GEO_HIT_AG=1
            fi
        done
        if [ "$GEO_SERVICE_ARGS" -eq 0 ] || [ "$GEO_HIT_AG" -eq 1 ]; then
            GEO_SUBCMD_TRIGGER=1
        fi
        ;;
esac
if [ "$GEO_SUBCMD_TRIGGER" -eq 1 ]; then
    sync_geodata
fi

# --- 4. 执行 ---
# exec 让 Docker Compose 接管脚本进程；容器启动、停止和信号处理都由它直接承接。
exec docker compose "${PARAMS[@]}" "$@"