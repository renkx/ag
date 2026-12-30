#!/bin/sh

# 配置说明：
# SERVER_REGION：
#   部署时手动指定服务器网络归属，不进行在线或离线自动识别。
#   CN：使用国内上游和规则，适合服务器出口位于中国大陆的网络。
#   GLOBAL：使用全球上游和规则，适合非中国大陆服务器。
#   未设置时默认 GLOBAL；无效值会回退 GLOBAL，避免误用国内上游。
# IPV6_MODE：
#   auto：根据默认路由和全局 IPv6 地址自动切换。
#   enabled/yes/on：始终保留 IPv6 AAAA 查询，force-AAAA-SOA=no。
#   disabled/no/off：始终屏蔽 IPv6 AAAA 查询，force-AAAA-SOA=yes。
#   未设置时默认 auto；无效值也会回退到 auto。
# IPV6_CHECK_INTERVAL：
#   auto 模式下网络状态和外部配置文件的检测间隔，单位为秒。
#   未设置时默认 30 秒；非法值回退为 30 秒，低于 1 秒会按 1 秒处理。
#   该间隔同时决定外部配置的生效延迟（重载为轮询式，非 inotify）。
# IPV6_STABLE_CHECKS：
#   auto 模式下 IPv6 状态变化需要连续确认的检测次数。
#   未设置时默认 3；连续状态一致后才重载，防止网络短暂抖动。
# SPEED_MODE：
#   SmartDNS 保底模板使用的 IP 延迟测速模式。
#   开启 NET_RAW 后默认 tcp-syn:443,tcp-syn:80,ping（NET_RAW 同时允许 ICMP raw 套接字，ping 可用），
#   优先发送 TCP SYN 测试 443/80，可降低测速资源占用并加快并发检测；最后回退 Ping。
#   官方源码在无 RAW socket 权限时会把 tcp-syn 自动回退为普通 tcp。
#   可设置为 ping、tcp:443、tcp-syn:443、none 等官方支持的模式。
#   若提供外部 /conf/smartdns/smartdns.conf，同名键会覆盖保底模板中的 speed-check-mode。
# RR_TTL_MIN：
#   SmartDNS 内置默认 600，会抬高所有上游响应的 TTL 下限
#   （实测上游 google.com TTL 86，默认配置下经 SmartDNS 返回 600）。
#   脚本默认改为 60：低于真实 TTL 时不干扰（实测 cloudflare.com 上游 216 → 仍返回 217），
#   只兜住 TTL 极短的动态记录，避免客户端频繁重查；设为 0 表示完全不设下限。
# PREFLIGHT_PORT：
#   重载前预检试加载配置时使用的临时 UDP 端口，需避开真实监听端口。
#   未设置时默认 15353；非法或超范围时回退为 15353。
#   若该端口已被占用，预检会自动跳过（返回“跳过”而非“失败”），避免把端口冲突误判成配置错误。
# LISTEN_MODE：
#   localhost：只监听 127.0.0.1（默认），适合仅给本机 xray 做 Private DNS。
#   lan：监听所有地址并启用 SmartDNS 客户端 ACL，供局域网其他机器使用该 DNS。
#     实测语义：acl-enable yes 表示默认拒绝，未匹配任何 client-rules 的客户端返回 REFUSED；
#     client-rules <cidr> -acl 才是放行该网段，两者必须同时存在，缺一不可。
#     IPv6 可用时绑定 [::]:53（Linux 下该套接字同时接受 IPv4 连接，已实测），
#     IPv6 不可用时退回 0.0.0.0:53；不能同时绑定两者，否则 Address already in use 导致启动失败。
#     注意：外部 smartdns.conf 若自带 client-rules 或 acl-enable，会整体替换模板中的同名键，
#     可能意外收紧放行范围导致局域网被拒；此时脚本会在日志中告警。
#   无效值回退为 localhost。
# LAN_ALLOW_CIDRS：
#   lan 模式下额外放行的客户端网段，空格分隔，例如 "192.168.50.0/24 10.10.0.0/16"。
#   脚本始终额外放行回环、RFC1918 私有段和 IPv6 ULA/link-local，无需在此重复。
# LOG_LEVEL：
#   保底模板的日志级别，未设置时默认 info，外部 smartdns.conf 中的 log-level 会覆盖它。
#   info 会记录每次查询的分流结果，例如
#     request: www.jobuse.cn, qtype: 1, group: ddns
#     result: www.jobuse.cn, type: A, group: ddns, rcode: NOERROR, ttl: 216, ip: ...
#   可直接看出域名命中了哪个 nameserver 组；要看到具体上游服务器需设为 debug
#   （debug 会输出全部上游收发，量大很多）。
#   实测开销：未命中缓存约 376 字节/查询、缓存命中约 149 字节/查询，p50 延迟 +0.03ms，可忽略。
#   info/debug 级别会自动关闭 -x（屏幕输出），避免查询记录淹没 docker logs 并挤掉 ERROR/WARN；
#   此时致命错误仍会出现在 docker logs，查询记录请看下面的日志文件。
#   日志位置：容器内 /var/cache/logs/smartdns.log，对应宿主机 /var/cache/smartdns/logs/smartdns.log。
#   轮转由 SmartDNS 自身负责（实测 log-size 1024k x log-num 8 时自动 gzip，压缩比约 10:1），
#   与 Compose 的 json-file max-size 无关，后者只限制 docker logs 的 stdout 部分。
# 外部配置目录：
#   /conf/smartdns/smartdns.conf：可选的主配置；同名键覆盖保底模板，模板没有的键追加到末尾。
#   注意：合并按“每行第一个 token”分组，bind 与 bind-tcp 是两个不同的键。
#   外部只写 bind 时，模板中的 bind-tcp 仍保留 127.0.0.1:53，会造成 UDP/TCP 监听不一致；
#   改监听地址或端口时必须同时给出 bind 和 bind-tcp 两行。
#   /conf/smartdns/upstream.conf：可选的上游配置，存在时优先使用。
#   /conf/smartdns/ddns-rules.conf：可选的 DDNS 分流规则。
#   /conf/smartdns/conf.d/*.conf：可选的附加配置，启动和配置变化时都会自动加载。
# 对上述外部配置及目录下的 conf.d/*.conf 的内容变化，脚本会自动重生成配置并重载。
# 重载前先做配置预检（preflight）：用临时端口试加载新配置，捕获 SmartDNS 不会退出的静默错误，
# 例如拼错的指令（unsupported config at ...）和非法取值（如 cache-size notanumber，SmartDNS 不报错直接沿用默认）。
# 预检失败时保留上一份可用配置、不发送 SIGHUP，并创建 /etc/smartdns/.reload-failed。
# 新配置仍导致 SmartDNS 退出时自动回滚到上一份可用配置，输出 ERROR 日志，同样创建该标记文件，
# compose 的 healthcheck 会将容器标记为 unhealthy（docker ps 可见）。

# 路径变量：容器内部目录、宿主机挂载目录和最终配置位置。
# INTERNAL_DIR：SmartDNS 运行时读取的内部配置目录。
# EXTERNAL_DIR：docker-compose 挂载的外部配置目录。
# EXTRA_CONFS_DIR：/conf/smartdns/conf.d 下的附加配置目录。
INTERNAL_DIR="/etc/smartdns"
EXTERNAL_DIR="/conf/smartdns"
EXTRA_CONFS_DIR="$EXTERNAL_DIR/conf.d"
# FINAL_CONF：SmartDNS 实际加载的主配置，脚本每次会原子替换该文件。
FINAL_CONF="$INTERNAL_DIR/smartdns.conf"
# INTERNAL_TEMPLATE：始终生成的保底配置模板；外部主配置中的同名键会覆盖模板中的值。
INTERNAL_TEMPLATE="$INTERNAL_DIR/smartdns-internal.conf"
# LAST_GOOD_CONF：最近一次确认可正常运行的配置，重载失败时用于回滚。
LAST_GOOD_CONF="$INTERNAL_DIR/smartdns-last-good.conf"
# RELOAD_FAILED_FLAG：回滚或预检失败时创建的标记文件，compose healthcheck 据此将容器标记为 unhealthy。
RELOAD_FAILED_FLAG="$INTERNAL_DIR/.reload-failed"
# SMARTDNS_BIN：SmartDNS 可执行文件；/usr/sbin/smartdns 在官方镜像里是指向 run-smartdns 的符号链接。
SMARTDNS_BIN="/usr/sbin/smartdns"
# 持久化日志与缓存：compose 将宿主机 /var/cache/smartdns 挂载为容器内 /var/cache，
# 因此日志与缓存写入 /var/cache 下即可持久化，容器重建后仍可保留；不新增挂载点。
# 日志放在 /var/cache/logs（宿主机 /var/cache/smartdns/logs），避免与缓存文件混放。
LOG_FILE_PATH="/var/cache/logs/smartdns.log"
CACHE_FILE_PATH="/var/cache/smartdns.cache"
# PREFLIGHT_PORT：预检试加载配置时使用的临时监听端口。
# 预检必须带 -p - 禁止写 pid 文件：否则 SmartDNS 检测到 /run/smartdns.pid 中正在运行的实例，
# 会直接输出 "Server is already running" 并退出，被误判为配置致命错误。
# 预检会先确认该端口空闲，被占用时直接跳过预检，避免把端口冲突误判成配置错误。
PREFLIGHT_PORT="${PREFLIGHT_PORT:-15353}"

# LOG_LEVEL：保底模板的日志级别，外部 smartdns.conf 中的 log-level 会覆盖它。
# info 会为每次查询输出多行记录（含分流命中的 nameserver 组），实测约 376 字节/未命中查询、
# 149 字节/缓存命中查询，p50 延迟仅增加 0.03ms，家用场景开销可忽略。
LOG_LEVEL="${LOG_LEVEL:-info}"
case "$LOG_LEVEL" in
    off|fatal|error|warn|notice|info|debug)
        ;;
    *)
        echo "无效的 LOG_LEVEL=$LOG_LEVEL，已回退为 info。"
        LOG_LEVEL="info"
        ;;
esac

# 日志容量随级别调整：info/debug 会产生大量查询记录，需要更大的单文件与更多份数才能留住历史。
# 实测 1M x 8 在 info 级约可保留 2 万多条查询，轮转后自动 gzip（压缩比约 10:1），磁盘实际占用远低于名义值。
case "$LOG_LEVEL" in
    info|debug)
        LOG_SIZE="${LOG_SIZE:-1024k}"
        LOG_NUM="${LOG_NUM:-8}"
        ;;
    *)
        LOG_SIZE="${LOG_SIZE:-128k}"
        LOG_NUM="${LOG_NUM:-8}"
        ;;
esac

# 检查间隔、防抖次数和 IPv6 策略均可通过 Compose 环境变量覆盖。
# 未设置时分别使用 30 秒、连续 3 次和 auto。
IPV6_CHECK_INTERVAL="${IPV6_CHECK_INTERVAL:-30}"
IPV6_STABLE_CHECKS="${IPV6_STABLE_CHECKS:-3}"
IPV6_MODE="${IPV6_MODE:-auto}"
# RR_TTL_MIN：SmartDNS 默认 600 会抬高所有响应的 TTL 下限；设为 0 表示不设下限。
# 外部 smartdns.conf 中的 rr-ttl-min 会覆盖此值（同名键替换机制）。
# 默认 60：实测 rr-ttl-min 0 时长 TTL 域名（cloudflare.com 216）能原样保留，
# 说明下限不影响高于它的 TTL；设 60 只为兜住 TTL 极短的动态记录，避免客户端频繁重查。
RR_TTL_MIN="${RR_TTL_MIN:-60}"
# LISTEN_MODE：localhost（默认）仅本机；lan 开放局域网并启用客户端 ACL。
LISTEN_MODE="${LISTEN_MODE:-localhost}"
# LAN_ALLOW_CIDRS：lan 模式下额外放行的客户端网段（空格分隔）。
LAN_ALLOW_CIDRS="${LAN_ALLOW_CIDRS:-}"
# SPEED_MODE 只用于无外部 smartdns.conf 时生成保底模板；外部模板中的指令优先。
SPEED_MODE="${SPEED_MODE:-tcp-syn:443,tcp-syn:80,ping}"
# SERVER_REGION 部署时由 Compose/运维手动指定，不做自动地理识别。
SERVER_REGION="${SERVER_REGION:-GLOBAL}"

# 规范地区参数：仅接受 CN 和 GLOBAL，大小写也统一规范。
case "$SERVER_REGION" in
    CN|cn)
        SERVER_REGION="CN"
        ;;
    GLOBAL|global)
        SERVER_REGION="GLOBAL"
        ;;
    *)
        echo "无效的 SERVER_REGION=$SERVER_REGION，已回退为 GLOBAL。"
        SERVER_REGION="GLOBAL"
        ;;
esac

# 对数值型参数先做格式校验，避免非法值传入算术表达式或 sleep。
# IPV6_CHECK_INTERVAL 非数字或小于 1 时自动修正为安全的默认值。
case "$IPV6_CHECK_INTERVAL" in
    ''|*[!0-9]*)
        echo "无效的 IPV6_CHECK_INTERVAL=$IPV6_CHECK_INTERVAL，已回退为 30 秒。"
        IPV6_CHECK_INTERVAL=30
        ;;
esac

if [ "$IPV6_CHECK_INTERVAL" -lt 1 ]; then
    IPV6_CHECK_INTERVAL=1
fi

# IPV6_STABLE_CHECKS 是 IPv6 状态防抖的连续确认次数。
# 容许最小值为 1；非法值或小于 1 的值统一回退为默认值 3。
case "$IPV6_STABLE_CHECKS" in
    ''|*[!0-9]*)
        echo "无效的 IPV6_STABLE_CHECKS=$IPV6_STABLE_CHECKS，已回退为 3 次。"
        IPV6_STABLE_CHECKS=3
        ;;
esac

if [ "$IPV6_STABLE_CHECKS" -lt 1 ]; then
    IPV6_STABLE_CHECKS=1
fi

# IPV6_MODE 允许规范值和常见布尔别名；无效值回退到 auto 自动检测。
case "$IPV6_MODE" in
    auto|enabled|disabled|yes|no|on|off)
        ;;
    *)
        echo "无效的 IPV6_MODE=$IPV6_MODE，已回退为 auto。"
        IPV6_MODE="auto"
        ;;
esac

# LISTEN_MODE 只接受 localhost 和 lan；无效值回退 localhost，避免误将服务暴露到局域网。
case "$LISTEN_MODE" in
    localhost|lan)
        ;;
    all)
        # 兼容早期写法：all 等同于不带 ACL 的 lan 监听范围，但存在开放解析器风险，明确提示改用 lan。
        echo "LISTEN_MODE=all 会暴露无 ACL 的开放解析器，已按 lan 处理（自动放行私有网段并拒绝其他客户端）。"
        LISTEN_MODE="lan"
        ;;
    *)
        echo "无效的 LISTEN_MODE=$LISTEN_MODE，已回退为 localhost。"
        LISTEN_MODE="localhost"
        ;;
esac

# RR_TTL_MIN 必须是纯数字（允许 0，表示不设 TTL 下限）。非法值回退为 SmartDNS 内置默认 600。
case "$RR_TTL_MIN" in
    ''|*[!0-9]*)
        echo "无效的 RR_TTL_MIN=$RR_TTL_MIN，已回退为 600。"
        RR_TTL_MIN=600
        ;;
esac

# PREFLIGHT_PORT 必须是 1-65535 的端口号。非法值回退为默认 15353。
case "$PREFLIGHT_PORT" in
    ''|*[!0-9]*)
        echo "无效的 PREFLIGHT_PORT=$PREFLIGHT_PORT，已回退为 15353。"
        PREFLIGHT_PORT=15353
        ;;
esac
if [ "$PREFLIGHT_PORT" -lt 1 ] || [ "$PREFLIGHT_PORT" -gt 65535 ]; then
    echo "PREFLIGHT_PORT=$PREFLIGHT_PORT 超出范围，已回退为 15353。"
    PREFLIGHT_PORT=15353
fi

# --- IPv6 状态检测 ---
# IPv6 只有同时具备默认路由和全局作用域地址才算可用。
# 使用 host network 时，这两个状态都能实时反映宿主机网络变化。
ipv6_available() {
    if command -v ip >/dev/null 2>&1; then
        # 优先使用 iproute2：同时要求存在默认路由和处于 up 状态的全局 IPv6 地址。
        ip -6 route show default 2>/dev/null | grep -qE '(^|[[:space:]])default([[:space:]]|$)' || return 1
        # 排除 tentative/dadfailed 地址：DAD 未完成或失败的地址不可用于外部通信。
        ip -6 addr show scope global up 2>/dev/null | grep 'inet6 ' | grep -qvE 'tentative|dadfailed' || return 1
        return 0
    fi

    # ip 命令不可用时的保底检测。
    # /proc/net/if_inet6 中 $4 等于 00 表示地址作用域为全局；随后检查 IPv6 默认路由。
    if [ -r /proc/net/if_inet6 ]; then
        awk '$4 == "00" { found=1 } END { exit found ? 0 : 1 }' /proc/net/if_inet6 || return 1
        if [ -r /proc/net/ipv6_route ]; then
            awk '$1 == "00000000000000000000000000000000" && $2 == "00" { found=1 } END { exit found ? 0 : 1 }' /proc/net/ipv6_route && return 0
        fi
        return 1
    fi

    return 1
}

# ipv6_kernel_supported：仅判断内核是否启用 IPv6 协议栈，不要求有全局地址或默认路由。
# 用于决定能否绑定 [::]：协议栈存在时即使没有 IPv6 出口，绑定依然成功且可双栈接收 IPv4 连接；
# 协议栈被禁用（如 ipv6.disable=1）时绑定 [::] 会直接启动失败。
ipv6_kernel_supported() {
    if [ -r /proc/net/if_inet6 ]; then
        grep -q . /proc/net/if_inet6 && return 0
        return 1
    fi
    if command -v ip >/dev/null 2>&1; then
        ip -6 addr show lo 2>/dev/null | grep -q 'inet6 ' && return 0
    fi
    return 1
}

# 将 IPV6_MODE 统一转换为布尔状态。
# auto：调用 ipv6_available() 实时判断；enabled：始终可用；disabled：始终不可用。
ipv6_policy_available() {
    case "$IPV6_MODE" in
        enabled|yes|on)
            return 0
            ;;
        disabled|no|off)
            return 1
            ;;
        auto)
            ipv6_available
            ;;
    esac
}

# config_signature：
# 1. 收集地区模式和外部主配置、上游、DDNS、conf.d 的存在状态及校验和。
# 2. 最后对整组内容再次 cksum，得到一个可比较的单一签名。
# 配置内容变化时重生成 smartdns.conf 并发送 SIGHUP。
# 注意：SIGHUP 由 -R 监控进程处理为 SmartDNS 子进程整体重启（容器不重启，缓存在退出时落盘）；
# 因此该机制依赖 -R，若去掉 -R，SIGHUP 会直接终止 SmartDNS。
config_signature() {
    {
        # 地区模式和测速模式会影响保底配置，因此也纳入签名。
        printf 'SERVER_REGION=%s\n' "$SERVER_REGION"
        printf 'SPEED_MODE=%s\n' "$SPEED_MODE"
        printf 'RR_TTL_MIN=%s\n' "$RR_TTL_MIN"
        # 监听模式和放行网段会改变生成的 bind/ACL 指令，必须纳入签名，否则改环境变量后不会重载。
        printf 'LISTEN_MODE=%s\n' "$LISTEN_MODE"
        printf 'LAN_ALLOW_CIDRS=%s\n' "$LAN_ALLOW_CIDRS"
        printf 'LOG_LEVEL=%s\nLOG_SIZE=%s\nLOG_NUM=%s\n' "$LOG_LEVEL" "$LOG_SIZE" "$LOG_NUM"
        # 单个主配置文件有变化时输出其校验和；不存在时固定记为 absent。
        printf 'smartdns.conf='
        if [ -f "$EXTERNAL_DIR/smartdns.conf" ]; then
            cksum "$EXTERNAL_DIR/smartdns.conf"
        else
            echo 缺失
        fi
        printf 'upstream.conf='
        if [ -f "$EXTERNAL_DIR/upstream.conf" ]; then
            cksum "$EXTERNAL_DIR/upstream.conf"
        else
            echo 缺失
        fi
        printf 'ddns-rules.conf='
        if [ -f "$EXTERNAL_DIR/ddns-rules.conf" ]; then
            cksum "$EXTERNAL_DIR/ddns-rules.conf"
        else
            echo 缺失
        fi

        if [ -d "$EXTRA_CONFS_DIR" ]; then
            find "$EXTRA_CONFS_DIR" -maxdepth 1 -type f -name "*.conf" | sort | while read -r f; do
                cksum "$f"
            done
        else
            echo "conf.d=缺失"
        fi
        # 上述管道中的 cksum 输出同时包含路径和内容校验值，
        # 因此 conf.d 中的新增、删除、重命名和内容修改都会改变最终签名。
    } | cksum
}

# 确保运行时配置目录存在；该目录位于容器内部，不会影响宿主机挂载文件。
mkdir -p "$INTERNAL_DIR"

# --- 1. 处理 DDNS/分流规则 (ddns-rules.conf) ---
# DDNS_CONF：最终拼接到主配置中的分流规则文件。
# 每次生成配置时重新选择，确保启动后新增、删除或替换外部文件都能生效。
refresh_ddns_config() {
    if [ -f "$EXTERNAL_DIR/ddns-rules.conf" ]; then
        echo "正在使用自定义 DDNS 分流规则：$EXTERNAL_DIR/ddns-rules.conf"
        DDNS_CONF="$EXTERNAL_DIR/ddns-rules.conf"
    else
        echo "正在生成默认 DDNS 分流规则..."
        DDNS_CONF="$INTERNAL_DIR/ddns-rules-default.conf"
        cat > "$DDNS_CONF" <<EOF
# DDNS 域名：关闭测速，降低 TTL，绑定到 ddns 组
domain-rules /20300808.xyz/ -no-cache -no-serve-expired -speed-check-mode none -rr-ttl 60 -nameserver ddns
domain-rules /20250618.xyz/ -no-cache -no-serve-expired -speed-check-mode none -rr-ttl 60 -nameserver ddns
domain-rules /rens.cc/ -no-cache -no-serve-expired -speed-check-mode none -rr-ttl 60 -nameserver ddns
domain-rules /jobuse.cn/ -no-cache -no-serve-expired -speed-check-mode none -rr-ttl 60 -nameserver ddns
EOF
    fi
}

# --- 2. 处理上游配置 ---
# 优先寻找通用的外部上游配置 upstream.conf
# UPSTREAM_FINAL：最终拼接到主配置中的上游配置文件。
# 外部 upstream.conf 优先级最高；否则根据 SERVER_REGION 生成保底配置。
# IPV6_USABLE：由 generate_config 在调用前写入的全局开关（yes/no）。
# IPv6 不可用时跳过所有 IPv6 上游：这些地址不仅无法连通，还会参与域名上游的 bootstrap 解析，
# 拖慢首次解析速度。
refresh_upstream_config() {
    if [ -f "$EXTERNAL_DIR/upstream.conf" ]; then
        echo "正在使用自定义上游配置：$EXTERNAL_DIR/upstream.conf"
        UPSTREAM_FINAL="$EXTERNAL_DIR/upstream.conf"
    else
        # 外部 upstream.conf 不存在时进入保底生成逻辑。
        # CN 使用国内公共 DNS，其他地区使用国际公共 DNS。
        if [ "$SERVER_REGION" = "CN" ]; then
            UPSTREAM_FINAL="$INTERNAL_DIR/upstream-internal.conf"
            cat > "$UPSTREAM_FINAL" <<EOF
# bootstrap：只用于解析域名上游，不参与普通查询，用853防止53被劫持
server-tls 223.5.5.5 -bootstrap-dns
server-tls 223.6.6.6 -bootstrap-dns
EOF
            if [ "$IPV6_USABLE" = "yes" ]; then
                cat >> "$UPSTREAM_FINAL" <<EOF
server-tls 2400:3200::1 -bootstrap-dns
server-tls 2400:3200:baba::1 -bootstrap-dns
EOF
            fi
            cat >> "$UPSTREAM_FINAL" <<EOF

# 默认主上游
server-tls dns.alidns.com
server-https https://dns.alidns.com/dns-query
server-tls dot.pub

# fallback：仅用于普通查询失败后的重试
server-tls dot.360.cn -fallback
server-https https://doh.360.cn/dns-query -fallback
server-quic dns.alidns.com -fallback

# DDNS专用组：-group 只负责把上游加入 ddns 组，不会把它移出默认组，
# 因此必须同时指定 -exclude-default-group，否则这两个上游仍会参与所有普通查询。
server-tls dns.alidns.com -group ddns -exclude-default-group
server-https https://dns.alidns.com/dns-query -group ddns -exclude-default-group
EOF
        else
            UPSTREAM_FINAL="$INTERNAL_DIR/upstream-internal.conf"
            cat > "$UPSTREAM_FINAL" <<EOF
# bootstrap：用于解析域名上游，不参与普通查询，用853防止53被劫持
server-tls 1.1.1.1 -bootstrap-dns
server-tls 8.8.8.8 -bootstrap-dns
EOF
            if [ "$IPV6_USABLE" = "yes" ]; then
                cat >> "$UPSTREAM_FINAL" <<EOF
server-tls 2001:4860:4860::8888 -bootstrap-dns
server-tls 2001:4860:4860::8844 -bootstrap-dns
EOF
            fi
            cat >> "$UPSTREAM_FINAL" <<EOF

# 默认主上游
server-tls dns.cloudflare.com
server-https https://cloudflare-dns.com/dns-query
server-tls dns.google
server-https https://dns.google/dns-query

# fallback：仅用于普通查询失败后的重试
server-tls one.one.one.one -fallback
server-tls dns.quad9.net -fallback
server-https https://1.1.1.1/dns-query -fallback
server-https https://dns.quad9.net/dns-query -fallback

# DDNS专用组：-group 只负责把上游加入 ddns 组，不会把它移出默认组，
# 因此必须同时指定 -exclude-default-group，否则这两个上游仍会参与所有普通查询。
server-tls dns.cloudflare.com -group ddns -exclude-default-group
server-https https://cloudflare-dns.com/dns-query -group ddns -exclude-default-group
EOF
        fi
        echo "未找到自定义 upstream.conf，已生成 $SERVER_REGION 地区的内部默认上游配置（IPv6 上游：$IPV6_USABLE）。"
    fi
}

# 每次重新生成最终配置时同时刷新 DDNS 规则和上游配置，
# 这样运行时新增、修改或删除外部文件后都能立即纳入下一次重载。
refresh_external_modules() {
    refresh_ddns_config
    refresh_upstream_config
}

# merge_external_template：
# 以保底模板为基础，读取外部 smartdns.conf 中的第一个键作为配置键。
# 模板中存在同名键时，用外部该键的所有配置行替换模板中的对应行；
# 模板中不存在的键则按外部出现顺序追加到模板末尾。
# 注释和空行不从外部复制到合并结果中。
merge_external_template() {
    external_conf="$1"
    template_conf="$2"
    merged_conf="$3"

    awk '
        function trim(value) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            return value
        }

        function config_key(line, cleaned, parts) {
            cleaned = trim(line)
            if (cleaned == "" || substr(cleaned, 1, 1) == "#") {
                return ""
            }
            split(cleaned, parts, /[[:space:]]+/)
            return parts[1]
        }

        FILENAME == ARGV[1] {
            line = $0
            key = config_key(line)
            if (key == "") {
                next
            }
            if (!(key in external_seen)) {
                external_seen[key] = 1
                external_key_count++
                external_keys[external_key_count] = key
            }
            external_line_count[key]++
            external_lines[key, external_line_count[key]] = line
            next
        }

        FILENAME == ARGV[2] {
            line = $0
            key = config_key(line)

            if (key == "" || !(key in external_seen)) {
                print line
                next
            }

            template_seen[key] = 1
            if (!(key in template_replaced)) {
                template_replaced[key] = 1
                for (i = 1; i <= external_line_count[key]; i++) {
                    print external_lines[key, i]
                }
            }
            next
        }

        END {
            for (i = 1; i <= external_key_count; i++) {
                key = external_keys[i]
                if (!(key in template_seen)) {
                    for (j = 1; j <= external_line_count[key]; j++) {
                        print external_lines[key, j]
                    }
                }
            }
        }
    ' "$external_conf" "$template_conf" > "$merged_conf"
}

# build_listen_block：按 LISTEN_MODE 生成监听与客户端 ACL 指令，无参数。
# localhost：仅监听 127.0.0.1，供本机 xray 做 Private DNS，不生成任何 ACL。
# lan：监听全部地址，并强制配合 acl-enable yes（默认拒绝）+ client-rules <cidr> -acl（放行），
#      否则容器所在宿主机一旦有公网出口就会变成开放解析器。
build_listen_block() {
    if [ "$LISTEN_MODE" = "lan" ]; then
        # 绑定和 IPv6 放行网段必须由同一个判据决定，否则会出现“绑了 0.0.0.0 却下发 ::1/128 规则”的错配。
        # 这里用内核 IPv6 协议栈是否存在，而不是 IPV6_MODE 的策略值：
        # IPV6_MODE=enabled 只表示“不要屏蔽 AAAA”，不代表内核有 IPv6 栈；
        # 若据此绑定 [::] 会直接 Address family not supported 启动失败并陷入重启循环。
        # 协议栈存在时只绑 [::]：Linux 下 IPv6 套接字默认 dual-stack，可同时接收 IPv4 连接（已实测）。
        bind_family="ipv4"
        if ipv6_kernel_supported; then
            bind_family="dualstack"
        fi

        if [ "$bind_family" = "dualstack" ]; then
            echo "bind [::]:53"
            echo "bind-tcp [::]:53"
        else
            echo "bind 0.0.0.0:53"
            echo "bind-tcp 0.0.0.0:53"
        fi
        echo ""
        echo "# 客户端 ACL：acl-enable yes 为默认拒绝，未匹配下面任何 client-rules 的客户端返回 REFUSED。"
        echo "acl-enable yes"

        # 回环 + RFC1918 始终放行；仅当确实绑定了 [::] 时才追加 IPv6 放行网段。
        builtin_cidrs="127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
        if [ "$bind_family" = "dualstack" ]; then
            builtin_cidrs="$builtin_cidrs ::1/128 fc00::/7 fe80::/10"
        fi

        # 运维自定义网段追加在内置网段之后。非法条目必须显式告警，不能静默丢弃，
        # 否则运维会误以为网段已放行；与内置网段重复的条目跳过，保持生成结果干净可预测。
        # set -f 关闭 glob 展开：LAN_ALLOW_CIDRS 里的 * 等字符不应被替换成当前目录文件名。
        # 本函数在命令替换的子 shell 中执行，因此不会影响主脚本的 shell 选项。
        set -f
        emitted_cidrs=""
        for cidr in $LAN_ALLOW_CIDRS $builtin_cidrs; do
            if ! printf '%s' "$cidr" | grep -qE '^[0-9a-fA-F:.]+(/[0-9]{1,3})?$'; then
                echo "[WARN] 忽略非法的放行网段条目：$cidr" >&2
                continue
            fi
            # 去重：只输出首次出现的条目。
            case " $emitted_cidrs " in
                *" $cidr "*) continue ;;
            esac
            emitted_cidrs="$emitted_cidrs $cidr"
            echo "client-rules $cidr -acl"
        done
        set +f
        return 0
    fi

    # localhost 模式：保持仅监听 IPv4 回环。
    # 这里不额外绑定 ::1:53——本机 IPv6 回环是否可用难以稳定判定，一旦 ::1 不可绑定会直接启动失败，
    # 而 xray 的 Private DNS 指向 127.0.0.1，无需 IPv6 回环监听。
    echo "bind 127.0.0.1:53"
    echo "bind-tcp 127.0.0.1:53"
}

# warn_if_external_overrides_acl：外部主配置自带 acl-enable/client-rules 时会整体替换模板同名键，
# 可能意外收紧放行范围，让局域网客户端被 REFUSED；这里只做提示，不改写用户配置。
warn_if_external_overrides_acl() {
    external_conf="$1"
    [ -f "$external_conf" ] || return 0
    [ "$LISTEN_MODE" = "lan" ] || return 0

    if grep -qE '^[[:space:]]*(acl-enable|client-rules)([[:space:]]|$)' "$external_conf"; then
        echo "[WARN] LISTEN_MODE=lan 且外部 smartdns.conf 自带 acl-enable/client-rules：" >&2
        echo "[WARN] 同名键会整体替换本脚本生成的放行网段，请确认局域网客户端仍在放行范围内。" >&2
    fi
}

# SPEED_MODE：保底模板使用的测速模式。
# 开启 NET_RAW 后默认使用 TCP-SYN 443、TCP-SYN 80，再回退 Ping；
# 未授予 RAW socket 权限时，官方源码会自动回退为普通 TCP。
# 外部 smartdns.conf 中的 speed-check-mode 若存在，将保持原值并优先生效。

# --- 3. 确定并刷新主配置 smartdns.conf ---
# generate_config：
# 1. local_status=yes 表示 IPv6 策略允许 AAAA，追加 force-AAAA-SOA no。
# 2. local_status=no 表示屏蔽 AAAA，追加 force-AAAA-SOA yes。
# 3. 先复制到临时文件并移除旧动态指令，再原子替换最终配置，避免读取到半成品。
generate_config() {
    # local_status 是本次生成使用的 IPv6 策略状态，不是原始网络结果。
    # BASE_CONF 保存合并后的主配置副本。
    # NEXT_CONF 是包含动态模块和 force-AAAA-SOA 指令的完整临时配置。
    local_status="$1"
    # IPV6_USABLE 供 refresh_upstream_config 决定是否生成 IPv6 上游。
    IPV6_USABLE="$local_status"
    # 每次生成前刷新外部模块，不能只依赖启动时保存的路径。
    refresh_external_modules
    BASE_CONF="$INTERNAL_DIR/.smartdns-base.conf.$$"
    MERGED_CONF="$INTERNAL_DIR/.smartdns-merged.conf.$$"
    NEXT_CONF="$INTERNAL_DIR/.smartdns.conf.$$"
    # 清理历史残留的临时文件（例如上一次进程被强杀时留下的），避免长期运行后累积。
    # 这里只匹配本脚本的命名格式，不会碰到 smartdns.conf 等正式文件。
    rm -f "$INTERNAL_DIR"/.smartdns-base.conf.* \
        "$INTERNAL_DIR"/.smartdns-merged.conf.* \
        "$INTERNAL_DIR"/.smartdns.conf.* \
        "$INTERNAL_DIR"/.preflight.conf.* \
        "$INTERNAL_DIR"/.preflight.log.* 2>/dev/null

    echo "正在生成内部保底模板：$INTERNAL_TEMPLATE"
    # 监听与 ACL 指令随 LISTEN_MODE、IPv6 状态变化，因此单独生成后拼接，不能写死在模板里。
    LISTEN_BLOCK="$(build_listen_block)"
    warn_if_external_overrides_acl "$EXTERNAL_DIR/smartdns.conf"
    # 始终生成内部保底模板；它用于提供外部主配置未覆盖的默认键值。
    cat > "$INTERNAL_TEMPLATE" <<EOF
# 监听地址（LISTEN_MODE=$LISTEN_MODE）
$LISTEN_BLOCK

# 日志级别 fatal,error,warn,notice,info,debug 默认error。
# info 级会为每次查询输出多行记录，可直接看出分流域名走了哪个 nameserver 组：
#   request: www.jobuse.cn, qtype: 1, group: ddns
#   result:  www.jobuse.cn, client: 127.0.0.1, qtype: 1, group: ddns, time: 715ms
# 要看具体上游 IP 需要 debug 级（send query to server 1.1.1.1:853），日志量更大，不建议常开。
log-level $LOG_LEVEL
# 日志写入持久化目录（宿主机 /var/cache/smartdns/logs），容器重建后仍可查看历史查询记录。
# 注意：这里的容量由 SmartDNS 自己的 log-size x log-num 控制，与 compose 的 logging.max-size 无关；
# 后者只限制 Docker json-file（即 stdout/stderr，由 -x 输出）。两套机制各自独立轮转，均有上限。
log-file $LOG_FILE_PATH
# 单个日志文件大小上限（支持 k/m/g 后缀）与保留份数；超出后旧文件自动 gzip 压缩并滚动删除。
# 按 LOG_LEVEL 取值：实测 info 级约 376 字节/未命中查询、149 字节/缓存命中查询，
# 1M x 8 约可保留 2 万多条查询；warn/error 级几乎不产生查询记录，128k x 8 足够。
# 警告：log-num 设为 0 是完全关闭文件日志，不是不限制数量的意思。
log-size $LOG_SIZE
log-num $LOG_NUM

# 缓存条目数上限（0 为禁用，-1 为自动按内存推导）
cache-size 65536
# 允许返回给客户的最大IP数量（SmartDNS 内置默认同为 8，此处显式固定，避免上游默认值变化影响结果）
max-reply-ip-num 8

# 开启域名预取
prefetch-domain yes

# 开启过期缓存
serve-expired yes
# 过期缓存最长只保留 600 秒
# 超过秒数没更新的数据直接丢弃，强制重新查询，确保 IP 不会太旧
serve-expired-ttl 600
# 此时间表示当缓存中域名TTL超时时，返回给客户端的TTL时间，让客户端在下列TTL时间后再次查询。
serve-expired-reply-ttl 3
# 过期缓存预取刷新的等待时间（秒）；为 0 时由 serve-expired-ttl 推导
serve-expired-prefetch-time 300

# 双栈地址优选：IPv4/IPv6 延迟差超过 30ms 时优选较快的一方
dualstack-ip-selection yes
dualstack-ip-selection-threshold 30

# 允许的最小 TTL 值：SmartDNS 默认 600，会把上游较短的 TTL 抬高（实测上游 280 → 返回 600）。
# 通过 RR_TTL_MIN 环境变量调整；设为 0 表示不设下限，尽量保留上游真实 TTL。
rr-ttl-min $RR_TTL_MIN
# 记录 TTL 的最大值（秒）
# rr-ttl-max 3600
# 返回给客户端的 TTL 最大值（秒），客户端最迟 10 分钟后重新查询
# rr-ttl-reply-max 600

# 缓存持久化
cache-persist yes
# 缓存持久化文件路径（位于挂载卷内，容器重建后热启动可直接命中）
cache-file $CACHE_FILE_PATH
# 运行期间每隔一小时保存一次（防止意外断电丢失）
cache-checkpoint-time 3600

# 测速模式列表：ping、tcp:端口、tcp-syn:端口，多个用逗号分隔
speed-check-mode $SPEED_MODE
EOF

    if [ -f "$EXTERNAL_DIR/smartdns.conf" ]; then
        echo "正在将外部主配置覆盖并合并到内部保底模板：$EXTERNAL_DIR/smartdns.conf"
        merge_external_template "$EXTERNAL_DIR/smartdns.conf" "$INTERNAL_TEMPLATE" "$MERGED_CONF"
        # 同目录内 mv 是原子改名，比 cp + rm 少一次完整写入。
        mv -f "$MERGED_CONF" "$BASE_CONF"
    else
        echo "未找到外部 smartdns.conf，正在使用内部保底模板生成最终配置。"
        cp "$INTERNAL_TEMPLATE" "$BASE_CONF"
    fi

    # 移除主配置中的旧 force-AAAA-SOA，保证动态状态是唯一的最终值。
    # 使用临时文件分离原始配置和生成后的最终配置，避免重复追加或配置残留。
    awk '
        /^[[:space:]]*force-AAAA-SOA([[:space:]]|$)/ { next }
        { print }
    ' "$BASE_CONF" > "$NEXT_CONF"

    # --- 4. 有序汇编配置 ---
    # 汇编顺序固定为：主配置 -> 上游配置 -> DDNS规则 -> conf.d附加配置 -> 动态IPv6策略。
    # conf.d 中按文件名排序后追加，结果可预测；只加载一级目录中的 *.conf。
    {
        echo ""
        echo "# --- 自动追加模块开始 ---"
        echo "conf-file $UPSTREAM_FINAL"
        echo "conf-file $DDNS_CONF"

        # 只有当宿主机挂载的 conf.d 目录存在时才进行扫描
        if [ -d "$EXTRA_CONFS_DIR" ]; then
            echo "正在扫描附加配置目录：$EXTRA_CONFS_DIR..." >&2
            # -maxdepth 1: 不递归子目录; -type f: 只匹配文件; -name "*.conf": 匹配后缀
            find "$EXTRA_CONFS_DIR" -maxdepth 1 -type f -name "*.conf" | sort | while read -r f; do
                echo "conf-file $f"
            done
        else
            echo "提示：未找到附加配置目录 $EXTRA_CONFS_DIR，已跳过。" >&2
        fi

        echo "# --- 自动追加模块结束 ---"
        if [ "$local_status" = "yes" ]; then
            echo "force-AAAA-SOA no"
        else
            echo "force-AAAA-SOA yes"
        fi
    } >> "$NEXT_CONF"

    # mv 是同目录原子替换；生成失败时保留上一份配置。
    mv -f "$NEXT_CONF" "$FINAL_CONF"
    rm -f "$BASE_CONF"
}

# validate_acl_safety：检查最终配置里 ACL 是否会挡掉本机回环。
# 背景：acl-enable yes 是默认拒绝语义，只要配置里出现了 acl-enable yes，
# 就必须存在覆盖 127.0.0.0/8 的 client-rules 放行条目，否则本机 xray 的 Private DNS 会全部 REFUSED。
# 外部 smartdns.conf 的 client-rules 会整体替换模板生成的放行网段（同名键替换机制），
# 很容易在改端口/网段时误删回环放行，而这份配置本身完全合法，预检和 SmartDNS 都不会报错，
# 因此必须在这里静态校验。返回 1 表示应放弃本次重载。
# 会一并扫描 conf-file 引用的文件（上游、DDNS、conf.d），因为 acl-enable/client-rules
# 同样可以写在那些文件里生效，只看主配置会漏判。
validate_acl_safety() {
    conf="$1"
    scan_list="$INTERNAL_DIR/.acl-scan.$$"
    next_list="$scan_list.next"

    printf '%s\n' "$conf" > "$scan_list"
    # 逐轮展开 conf-file 引用（限两级），用文件承载列表，避免路径分词和 glob 展开问题。
    level=0
    while [ "$level" -lt 2 ]; do
        : > "$next_list"
        while IFS= read -r f; do
            [ -f "$f" ] || continue
            grep -E '^[[:space:]]*conf-file[[:space:]]+/' "$f" 2>/dev/null |
                awk '{print $2}' >> "$next_list"
        done < "$scan_list"
        if [ ! -s "$next_list" ]; then
            break
        fi
        cat "$next_list" >> "$scan_list"
        level=$((level + 1))
    done

    # busybox ash 不支持进程替换，用临时文件承载匹配结果。
    acl_on="$scan_list.acl"
    acl_allow="$scan_list.allow"
    : > "$acl_on"
    : > "$acl_allow"
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        grep -E '^[[:space:]]*acl-enable[[:space:]]+yes([[:space:]]|$)' "$f" >> "$acl_on" 2>/dev/null
        # 放行条目必须带 -acl：不带 -acl 的 client-rules 只设置行为标志，不会放行客户端。
        # 视为覆盖回环的写法：任何 127.* 前缀（127.0.0.0/8、127.0.0.1/32 等）或 0.0.0.0/0 全网放行。
        grep -E '^[[:space:]]*client-rules[[:space:]]+(127\.|0\.0\.0\.0/0)' "$f" 2>/dev/null |
            grep -- '-acl' >> "$acl_allow" 2>/dev/null
    done < "$scan_list"

    # 没有任何文件启用 acl-enable yes 时不存在默认拒绝；启用且存在回环放行条目时通过。
    if [ ! -s "$acl_on" ] || [ -s "$acl_allow" ]; then
        rm -f "$scan_list" "$next_list" "$acl_on" "$acl_allow"
        return 0
    fi

    rm -f "$scan_list" "$next_list" "$acl_on" "$acl_allow"
    echo "[ERROR] 配置启用了 acl-enable yes，但没有任何带 -acl 的 client-rules 放行回环地址。" >&2
    echo "[ERROR] 本机回环查询会被 REFUSED，xray 的 Private DNS 将失效。" >&2
    echo "[ERROR] 请在外部配置中加入 client-rules 127.0.0.0/8 -acl，或改用 LISTEN_MODE=localhost。" >&2
    return 1
}

# preflight_check：重载前用临时端口试加载候选配置，捕获 SmartDNS 不会退出的静默错误。
# 背景：拼错的指令只打印一行 "unsupported config at ..."，进程照常运行；非法取值（如 cache-size abc）
# 更是完全无输出、直接沿用默认值。仅靠“进程是否退出”判断配置是否有效会漏掉这两类问题。
# 返回码：0 = 通过；1 = 发现致命或无效配置；2 = 因端口占用/命令缺失而跳过（视为通过，不阻塞启动）。
# 注意：预检副本会剔除全部监听类 bind 行并注入 PREFLIGHT_PORT，同时改写 cache-file 指向临时文件，
# 避免与运行中的实例抢端口、抢缓存文件（cache-size 为 0 时 SmartDNS 会 unlink 缓存文件）。
# 覆盖范围：预检负责非致命问题（拼错指令、非法取值），这两类问题 SmartDNS 不会退出、回滚机制捕获不到；
# 监听地址写错（bind ip address invalid）属于致命错误，剔除 bind 行后预检无法发现，
# 但发送 SIGHUP 后子进程会立即退出并失败，仍由 rollback_config 兜底，两类问题合起来覆盖完整。
# 只剔除 bind/bind-tcp/bind-tls/bind-https/bind-http，保留 bind-cert-* 等证书指令，避免误删配置。
preflight_check() {
    candidate_conf="$1"

    # ACL 静态校验必须先于端口检查：它不依赖外部命令，且能发现“配置合法但会拒掉本机”的致命组合。
    validate_acl_safety "$candidate_conf" || return 1

    if ! command -v nc >/dev/null 2>&1; then
        echo "预检跳过：镜像内没有 nc，无法确认 $PREFLIGHT_PORT 端口空闲。" >&2
        return 2
    fi

    # 端口已被占用时无法区分是“配置冲突”还是“上一次预检残留”，直接跳过，避免误判成配置错误。
    if nc -z -w1 127.0.0.1 "$PREFLIGHT_PORT" 2>/dev/null; then
        echo "预检跳过：端口 $PREFLIGHT_PORT 已被占用，改用运行结果判断配置有效性。" >&2
        return 2
    fi

    preflight_conf="$INTERNAL_DIR/.preflight.conf.$$"
    preflight_log="$INTERNAL_DIR/.preflight.log.$$"

    # 只剔除监听类指令（bind/bind-tcp/bind-tls/bind-https/bind-http），保留 bind-cert-* 等证书配置，
    # 这样证书路径错误也能在预检阶段暴露；再追加一次性端口和隔离的缓存、日志路径。
    grep -vE '^[[:space:]]*bind(-(tcp|tls|https?))?[[:space:]]' "$candidate_conf" > "$preflight_conf"
    {
        echo "bind 127.0.0.1:$PREFLIGHT_PORT"
        echo "cache-file $preflight_conf.cache"
        echo "log-file $preflight_log.file"
    } >> "$preflight_conf"

    # 预检日志必须落盘可查，追加在末尾以覆盖外部配置的 log-file（同名标量键后者生效，已实测）。
    # 直接前台运行会一直阻塞（SmartDNS 正常时不退出），因此后台启动后定时终止。
    # 不加 -x：实测 unsupported config 等错误走早期 printf，不受 log-level 和 -x 影响，
    # 去掉 -x 可减少 INFO/DEBUG 噪声，让预检输出更易读。
    "$SMARTDNS_BIN" -f -p - -c "$preflight_conf" > "$preflight_log" 2>&1 &
    preflight_pid=$!
    # busybox sh 没有内建 sleep 的异步取消能力，这里用短 sleep 后主动 TERM。
    sleep 3
    if ! kill -0 "$preflight_pid" 2>/dev/null; then
        # 3 秒内已自行退出：说明配置存在致命错误。
        preflight_rc=1
    else
        kill -TERM "$preflight_pid" 2>/dev/null
        wait "$preflight_pid" 2>/dev/null
        preflight_rc=0
    fi

    # 关键判据：unsupported config 由 SmartDNS 早期 printf 直接输出，不受 log-level 影响，
    # 实测 log-level error 时仍然可见，因此可以作为可靠的无效指令信号。
    if grep -qiE 'unsupported config|process config failed|load config failed|bind ip address invalid' "$preflight_log" 2>/dev/null; then
        preflight_rc=1
    fi

    echo "----- 预检输出（$PREFLIGHT_PORT）-----" >&2
    cat "$preflight_log" >&2 2>/dev/null
    echo "--------------------------------------" >&2
    rm -f "$preflight_conf" "$preflight_conf.cache" "$preflight_log" "$preflight_log.file"

    if [ "$preflight_rc" -ne 0 ]; then
        echo "[ERROR] 配置预检未通过，SmartDNS 可能忽略部分指令或拒绝加载。" >&2
        return 1
    fi
    return 0
}

# commit_config：新配置在一个监控周期后仍保持运行，视为已确认，保存为回滚基线并清除失败标记。
# 若上一次预检发现了无效指令，则保留失败标记（容器维持 unhealthy），直到某次预检通过的重载出现。
commit_config() {
    cp "$FINAL_CONF" "$LAST_GOOD_CONF.tmp" && mv -f "$LAST_GOOD_CONF.tmp" "$LAST_GOOD_CONF"
    if [ "$PREFLIGHT_FAILED" = "no" ]; then
        rm -f "$RELOAD_FAILED_FLAG"
    fi
}

# -x 会把日志同时写到 stdout。tlog 的屏幕输出与文件输出共用同一个级别、无法单独过滤，
# 所以 info/debug 级别下若开启 -x，docker logs 会被查询记录淹没，Compose 的 max-size 1m
# 轮转很快会把真正需要关注的 ERROR/WARN 挤出历史。此时关闭 -x，查询记录只看日志文件。
# warn/error/fatal/off 级别输出量很小，保留 -x 便于在 docker logs 里直接看到问题。
# 注意：即使不带 -x，"unsupported config"/"load config failed"/"bind ip address invalid"
# 这类启动期错误仍会通过早期 printf 出现在 docker logs 中，不会漏掉致命错误。
if [ "$LOG_LEVEL" = "info" ] || [ "$LOG_LEVEL" = "debug" ]; then
    SMARTDNS_ARGS="-R -f"
else
    SMARTDNS_ARGS="-R -f -x"
fi

# 启动 SmartDNS 后台进程并记录 PID（首次启动与回滚重启共用）。
# SMARTDNS_ARGS 是固定的 "-R -f" 或 "-R -f -x"，需要按空格分词展开成多个参数。
start_smartdns() {
    # shellcheck disable=SC2086
    "$SMARTDNS_BIN" $SMARTDNS_ARGS -c "$FINAL_CONF" &
    SMARTDNS_PID=$!
}

# rollback_config：新配置导致 SmartDNS 退出时，恢复上一份已确认的配置并重新启动。
# 成功回滚时创建失败标记并输出 ERROR 日志；没有可用基线时返回非 0，入口脚本随之退出。
rollback_config() {
    if [ ! -f "$LAST_GOOD_CONF" ]; then
        echo "[ERROR] SmartDNS 加载配置失败，且没有可回滚的上一份配置。" >&2
        return 1
    fi
    echo "[ERROR] SmartDNS 加载新配置失败，正在回滚到上一份可用配置：$LAST_GOOD_CONF" >&2
    cp "$LAST_GOOD_CONF" "$FINAL_CONF.rollback" && mv -f "$FINAL_CONF.rollback" "$FINAL_CONF" || return 1
    touch "$RELOAD_FAILED_FLAG"
    start_smartdns
    echo "[ERROR] 已使用上一份可用配置重新启动 SmartDNS（PID $SMARTDNS_PID），修复外部配置后保存即可自动重载。" >&2
    return 0
}

# 初始状态：
# IPV6_STATE 保存最终生效的状态；CANDIDATE 保存当前待确认的候选状态。
# STABLE_COUNT 记录候选状态连续检测到的次数。
# CONFIG_SIGNATURE 保存启动时外部配置的签名，后续用于检测变化。
if [ "$IPV6_MODE" = "auto" ]; then
    if ipv6_available; then
        IPV6_STATE="yes"
        echo "状态：IPv6 可用（存在默认路由和全局地址），模式=auto。"
    else
        IPV6_STATE="no"
        echo "状态：IPv6 不可用（缺少默认路由或全局地址），模式=auto。"
    fi
elif ipv6_policy_available; then
    IPV6_STATE="yes"
    echo "状态：已通过 IPV6_MODE=$IPV6_MODE 启用 IPv6。"
else
    IPV6_STATE="no"
    echo "状态：已通过 IPV6_MODE=$IPV6_MODE 禁用 IPv6。"
fi

generate_config "$IPV6_STATE"
IPV6_CANDIDATE="$IPV6_STATE"
IPV6_STABLE_COUNT=1
CONFIG_SIGNATURE="$(config_signature)"

# --- 启动前打印最终配置 ---
# 打印函数只负责展示生成后的内容，不参与配置生成或进程启动。
print_final_config() {
    echo "========================================"
    echo "           最终 SmartDNS 配置           "
    echo "========================================"
    cat "$FINAL_CONF"
    echo "========================================"
}

print_final_config

# 首次启动前同样预检：非致命问题（拼错指令）不阻塞启动，只记录错误并置 unhealthy 标记；
# 致命问题交给 SmartDNS 自身的退出码处理，容器重启策略会持续重试并在日志中暴露原因。
PREFLIGHT_FAILED="no"
preflight_check "$FINAL_CONF"
if [ "$?" -eq 1 ]; then
    echo "[ERROR] 首次启动的配置预检未通过，容器将保持 unhealthy，请检查上方预检输出。" >&2
    PREFLIGHT_FAILED="yes"
    touch "$RELOAD_FAILED_FLAG"
fi

# --- 5. 启动并持续监控 IPv6 状态 ---
# -R：SmartDNS 子进程崩溃或收到重载信号时，由官方监控进程重新拉起。
# 入口脚本保留在容器中运行，以便持续监测网络和外部配置变化。
echo "SmartDNS 正在启动，地区模式=$SERVER_REGION，日志级别=$LOG_LEVEL..."
if [ "$LOG_LEVEL" = "info" ] || [ "$LOG_LEVEL" = "debug" ]; then
    echo "查询记录见容器内 $LOG_FILE_PATH（已挂载到宿主机持久目录），docker logs 仅保留致命错误。"
fi
start_smartdns
# 启动后的配置尚未确认，下一监控周期确认存活后才保存为回滚基线；若启动即失败则回滚。
RELOAD_PENDING="yes"
if [ "$PREFLIGHT_FAILED" = "no" ]; then
    rm -f "$RELOAD_FAILED_FLAG"
fi

# shellcheck disable=SC2329
# 收到 TERM/INT 时先解除自身 trap，避免重复触发；再向 SmartDNS 发送 TERM。
# 等待子进程退出后容器入口退出，以容器化方式保持进程生命周期。
shutdown() {
    trap - TERM INT
    kill -TERM "$SMARTDNS_PID" 2>/dev/null || true
    wait "$SMARTDNS_PID" 2>/dev/null
    exit 143
}
trap shutdown TERM INT

while true; do
    if kill -0 "$SMARTDNS_PID" 2>/dev/null; then
        # SmartDNS 仍在运行：上一轮提交的新配置已通过一个监控周期，确认生效。
        if [ "$RELOAD_PENDING" = "yes" ]; then
            commit_config
            RELOAD_PENDING="no"
        fi
    elif [ "$RELOAD_PENDING" = "yes" ] && rollback_config; then
        # 新配置使 SmartDNS 退出，已回滚并重新启动；回滚后的配置不再待确认。
        RELOAD_PENDING="no"
    else
        # SmartDNS 正常退出，或无法回滚：结束入口脚本，交由容器重启策略处理。
        break
    fi
    # NEED_RELOAD 用于合并 IPv6 状态变化和外部配置变化。
    # 同一监测周期内同时变化时只生成一次配置并发送一次 SIGHUP。
    NEED_RELOAD="no"

    if [ "$IPV6_MODE" = "auto" ]; then
        if ipv6_available; then
            CURRENT_IPV6_STATE="yes"
        else
            CURRENT_IPV6_STATE="no"
        fi

        # 防抖计数：候选状态连续相同时递增；状态改变时重置为 1。
        if [ "$CURRENT_IPV6_STATE" = "$IPV6_CANDIDATE" ]; then
            IPV6_STABLE_COUNT=$((IPV6_STABLE_COUNT + 1))
        else
            IPV6_CANDIDATE="$CURRENT_IPV6_STATE"
            IPV6_STABLE_COUNT=1
        fi

        if [ "$IPV6_STABLE_COUNT" -ge "$IPV6_STABLE_CHECKS" ] &&
            [ "$IPV6_CANDIDATE" != "$IPV6_STATE" ]; then
            # 候选状态达到稳定次数后才更新生效状态并触发重载。
            IPV6_STATE="$IPV6_CANDIDATE"
            echo "IPv6 状态已连续稳定确认 $IPV6_STABLE_CHECKS 次：$IPV6_STATE。"
            NEED_RELOAD="yes"
            IPV6_STABLE_COUNT=1
        fi
    fi

    # 每个周期重新计算外部配置签名；签名变化表示文件、新增、删除或内容发生变化。
    CURRENT_CONFIG_SIGNATURE="$(config_signature)"
    if [ "$CURRENT_CONFIG_SIGNATURE" != "$CONFIG_SIGNATURE" ]; then
        echo "检测到外部 SmartDNS 配置变化，正在重新生成并重载配置..."
        CONFIG_SIGNATURE="$CURRENT_CONFIG_SIGNATURE"
        NEED_RELOAD="yes"
    fi

    if [ "$NEED_RELOAD" = "yes" ]; then
        # 先写出完整配置，再通过 HUP 重载；此顺序可避免进程读取到旧配置或半成品文件。
        generate_config "$IPV6_STATE"
        print_final_config

        # 重载前预检：发现致命或无效指令时保持原配置运行，仅标记 unhealthy，
        # 避免把已知有问题的配置推给正在服务的实例。
        PREFLIGHT_FAILED="no"
        preflight_check "$FINAL_CONF"
        if [ "$?" -eq 1 ]; then
            PREFLIGHT_FAILED="yes"
            touch "$RELOAD_FAILED_FLAG"
            # generate_config 已原子替换 FINAL_CONF，若不还原，容器下次重启会直接加载这份坏配置。
            if [ -f "$LAST_GOOD_CONF" ]; then
                cp "$LAST_GOOD_CONF" "$FINAL_CONF.restore" && mv -f "$FINAL_CONF.restore" "$FINAL_CONF"
                rm -f "$FINAL_CONF.restore"
                echo "[ERROR] 新配置预检未通过，已放弃本次重载并还原 $FINAL_CONF 为上一份可用配置。" >&2
            else
                echo "[ERROR] 新配置预检未通过，已放弃本次重载（暂无可还原的基线配置）。" >&2
            fi
        elif kill -HUP "$SMARTDNS_PID" 2>/dev/null; then
            RELOAD_PENDING="yes"
            echo "已向 SmartDNS（PID $SMARTDNS_PID）发送 SIGHUP 重载信号，将在下一周期确认。"
        else
            echo "无法发送 SIGHUP：SmartDNS 当前未运行。" >&2
        fi
    fi

    # 检测到 SmartDNS 退出时不能依赖此 sleep 保持循环，下一轮条件会自动退出。
    # 后台 sleep + wait：收到 TERM/INT 时 wait 立即返回并执行 trap，不必等待整个检测间隔。
    sleep "$IPV6_CHECK_INTERVAL" &
    wait "$!" 2>/dev/null
done

# wait 等待 SmartDNS/监控进程退出，并把其退出状态交还给容器运行时。
wait "$SMARTDNS_PID"
exit $?