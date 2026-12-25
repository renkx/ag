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
#   未设置时默认 10 秒；非法值回退为 10 秒，低于 1 秒会按 1 秒处理。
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
# 外部配置目录：
#   /conf/smartdns/smartdns.conf：可选的主配置；同名键覆盖保底模板，模板没有的键追加到末尾。
#   /conf/smartdns/upstream.conf：可选的上游配置，存在时优先使用。
#   /conf/smartdns/ddns-rules.conf：可选的 DDNS 分流规则。
#   /conf/smartdns/conf.d/*.conf：可选的附加配置，启动和配置变化时都会自动加载。
# 对上述外部配置及目录下的 conf.d/*.conf 的内容变化，脚本会自动重生成配置并重载。
# 新配置导致 SmartDNS 退出时自动回滚到上一份可用配置，输出 ERROR 日志，并创建 /etc/smartdns/.reload-failed，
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
# RELOAD_FAILED_FLAG：回滚时创建的标记文件，compose healthcheck 据此将容器标记为 unhealthy。
RELOAD_FAILED_FLAG="$INTERNAL_DIR/.reload-failed"

# 检查间隔、防抖次数和 IPv6 策略均可通过 Compose 环境变量覆盖。
# 未设置时分别使用 10 秒、连续 3 次和 auto。
IPV6_CHECK_INTERVAL="${IPV6_CHECK_INTERVAL:-10}"
IPV6_STABLE_CHECKS="${IPV6_STABLE_CHECKS:-3}"
IPV6_MODE="${IPV6_MODE:-auto}"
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
        echo "无效的 IPV6_CHECK_INTERVAL=$IPV6_CHECK_INTERVAL，已回退为 10 秒。"
        IPV6_CHECK_INTERVAL=10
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
# bootstrap：只用于解析域名上游，不参与普通查询
server-tcp 223.5.5.5 -bootstrap-dns
server-tcp 223.6.6.6 -bootstrap-dns
server-tcp 2400:3200::1 -bootstrap-dns
server-tcp 2400:3200:baba::1 -bootstrap-dns

# 默认主上游
server-tls dns.alidns.com
server-https https://dns.alidns.com/dns-query
server-tls dot.pub

# fallback：仅用于普通查询失败后的重试
server-tls dot.360.cn -fallback
server-https https://doh.360.cn/dns-query -fallback
server-quic dns.alidns.com -fallback

# DDNS专用组：归入 ddns 组，通常排除默认主上游
server-tls dns.alidns.com -group ddns
server-https https://dns.alidns.com/dns-query -group ddns
EOF
        else
            UPSTREAM_FINAL="$INTERNAL_DIR/upstream-internal.conf"
            cat > "$UPSTREAM_FINAL" <<EOF
# bootstrap：用于解析域名上游，不参与普通查询
server-tcp 1.1.1.1 -bootstrap-dns
server-tcp 8.8.8.8 -bootstrap-dns
server-tcp 2001:4860:4860::8888 -bootstrap-dns
server-tcp 2001:4860:4860::8844 -bootstrap-dns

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

# DDNS专用组：归入 ddns 组，通常排除默认主上游
server-tls dns.cloudflare.com -group ddns
server-https https://cloudflare-dns.com/dns-query -group ddns
EOF
        fi
        echo "未找到自定义 upstream.conf，已生成 $SERVER_REGION 地区的内部默认上游配置。"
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
    # 每次生成前刷新外部模块，不能只依赖启动时保存的路径。
    refresh_external_modules
    BASE_CONF="$INTERNAL_DIR/.smartdns-base.conf.$$"
    MERGED_CONF="$INTERNAL_DIR/.smartdns-merged.conf.$$"
    NEXT_CONF="$INTERNAL_DIR/.smartdns.conf.$$"

    echo "正在生成内部保底模板：$INTERNAL_TEMPLATE"
    # 始终生成内部保底模板；它用于提供外部主配置未覆盖的默认键值。
    cat > "$INTERNAL_TEMPLATE" <<EOF
# UDP
bind 127.0.0.1:53
# TCP
bind-tcp 127.0.0.1:53

# 日志级别 fatal,error,warn,notice,info,debug 默认error
log-level warn

# 缓存条目数上限（0 为禁用，-1 为自动）
cache-size 65536
# 允许返回给客户的最大IP数量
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

# 允许的最小 TTL 值
# rr-ttl-min 60
# 记录 TTL 的最大值（秒）
# rr-ttl-max 3600
# 返回给客户端的 TTL 最大值（秒），客户端最迟 10 分钟后重新查询
# rr-ttl-reply-max 600

# 缓存持久化
cache-persist yes
# 缓存持久化文件路径
cache-file /var/cache/smartdns.cache
# 运行期间每隔一小时保存一次（防止意外断电丢失）
cache-checkpoint-time 3600

# 测速模式列表：ping、tcp:端口、tcp-syn:端口，多个用逗号分隔
speed-check-mode $SPEED_MODE
EOF

    if [ -f "$EXTERNAL_DIR/smartdns.conf" ]; then
        echo "正在将外部主配置覆盖并合并到内部保底模板：$EXTERNAL_DIR/smartdns.conf"
        merge_external_template "$EXTERNAL_DIR/smartdns.conf" "$INTERNAL_TEMPLATE" "$MERGED_CONF"
        cp "$MERGED_CONF" "$BASE_CONF"
        rm -f "$MERGED_CONF"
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

# commit_config：新配置在一个监控周期后仍保持运行，视为已确认，保存为回滚基线并清除失败标记。
commit_config() {
    cp "$FINAL_CONF" "$LAST_GOOD_CONF.tmp" && mv -f "$LAST_GOOD_CONF.tmp" "$LAST_GOOD_CONF"
    rm -f "$RELOAD_FAILED_FLAG"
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
    /usr/sbin/smartdns -R -f -x -c "$FINAL_CONF" &
    SMARTDNS_PID=$!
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

# --- 5. 启动并持续监控 IPv6 状态 ---
# -R：SmartDNS 子进程崩溃或收到重载信号时，由官方监控进程重新拉起。
# 入口脚本保留在容器中运行，以便持续监测网络和外部配置变化。
echo "SmartDNS 正在启动，地区模式=$SERVER_REGION..."
/usr/sbin/smartdns -R -f -x -c "$FINAL_CONF" &
SMARTDNS_PID=$!
# 启动后的配置尚未确认，下一监控周期确认存活后才保存为回滚基线；若启动即失败则回滚。
RELOAD_PENDING="yes"
rm -f "$RELOAD_FAILED_FLAG"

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

        if kill -HUP "$SMARTDNS_PID" 2>/dev/null; then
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