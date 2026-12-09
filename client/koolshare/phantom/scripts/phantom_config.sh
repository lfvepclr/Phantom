#!/bin/sh
# Phantom koolshare 插件 —— 总控脚本
#
# 用法：/bin/sh phantom_config.sh <action>
#      （必须用 /bin/sh 绝对路径：Asuswrt 的 /usr/sbin/sh 是 memaccess，不是 shell）
#   1            保存配置并应用（enable=1 时启动隧道）
#   2            清空日志
#   3            一键测速
#   start        启动（开机 / 手工）
#   stop         停止并回滚路由与防火墙
#   restart      重启
#   status       打印状态
#   start_nat    nat-start 兜底（规则被冲掉时重启补回）
#   ks <0|1>     兼容入口（真实固件的开机路径是 init.d/S98phantom.sh start）
#   start_force  无视总开关强制启动（唯一例外，供安装脚本/SSH 排障）
#   cleanup      关闭状态下清理残留进程/规则/定时任务（页面「一键修复」）
#   health       一键网络体检（结果写 /tmp/upload/phantom_health.txt）
#   cron         重注册定时重启与看门狗
#   diag         输出诊断信息
#
# 软件中心通过 POST /_api/ {"id":N,"method":"phantom_config.sh","params":[flag],"fields":{...}}
# 调用本脚本：fields 由软件中心先写入 dbus，本脚本再从 dbus 读；
# 注意它把**请求 id 作为第一个参数**传进来，详见文末「调用约定」一节。
#
# POSIX sh only（BusyBox ash）。

module=phantom

# ---------------------------------------------------------------- 运行环境

# 安装布局由 install.sh 生成的 phantom.env 提供
for candidate in /koolshare/etc/phantom/phantom.env /jffs/phantom/phantom.env; do
    if [ -f "$candidate" ]; then
        . "$candidate"
        break
    fi
done

KS_MODE="${PHANTOM_KS:-1}"
SCRIPTS_DIR="${PHANTOM_SCRIPTS_DIR:-/koolshare/scripts}"
BIN_DIR="${PHANTOM_BIN_DIR:-/koolshare/bin}"
RUNTIME_DIR="${PHANTOM_RUNTIME_DIR:-/koolshare/etc/phantom}"
BIN="${BIN_DIR}/phantom"
# 运行期文件在 tmpfs：页面经 httpdb 的 /_temp/ 路由读，且不磨损 flash。
# 必须落在 /tmp/upload/ —— 本固件 httpd **不服务 docroot 下的 .txt**，
# 而 httpdb 的 /_temp/<name> 映射的正是 /tmp/upload/<name>
# （对照 ks_tar_install.sh 写 /tmp/upload/soft_log.txt + Module_Softsetting.asp
#  读 /_temp/soft_log.txt）。
LOG="${PHANTOM_LOG:-/tmp/upload/phantom_log.txt}"
STATUS_JSON="${PHANTOM_STATUS:-/tmp/upload/phantom_status.txt}"
PIDFILE="${PHANTOM_PIDFILE:-/tmp/phantom.pid}"
STATUS_PIDFILE="${PHANTOM_STATUS_PIDFILE:-/tmp/phantom_status.pid}"
ACTIVE_SNAPSHOT="${PHANTOM_ACTIVE_SNAPSHOT:-/tmp/phantom_active.env}"
LOCK_DIR="${PHANTOM_LOCK_DIR:-/tmp/phantom.lock.d}"
CONF_FILE="${PHANTOM_CONF:-${RUNTIME_DIR}/etc/phantom.toml}"
DOMAINS_FILE="${PHANTOM_DOMAINS:-${RUNTIME_DIR}/etc/proxy_domains.txt}"
USER_CONF="${RUNTIME_DIR}/etc/phantom.conf"
LOCK_HELD="${PHANTOM_LIFECYCLE_LOCK_HELD:-0}"

# gateway.rs 用 Command::new("ip") 调用外部命令，不写绝对路径，
# 所以必须保证 PATH 里有 /sbin 与 /usr/sbin。
# 追加而非前置：init.d 拉起时 PATH 可能很窄，但前面的条目（包括测试注入的
# mock 目录）优先级更高，不能被系统路径盖掉。
PATH="${PATH}:/sbin:/usr/sbin:/bin:/usr/bin:/koolshare/bin"
export PATH

# 关键：不要用裸 `sh`。
# Asuswrt 上 /usr/sbin/sh 是指向 /bin/memaccess 的软链（Broadcom 的
# dw/dh/db/sw/sh/sb 内存调试工具家族），而 sshd/cron 的非交互 PATH 把
# /usr/sbin 排在 /bin 前面，于是 `sh xxx.sh` 会跑到 memaccess 上并报
# "Address xxx is invalid"。所有内部调用一律用绝对路径。
if [ -x /bin/sh ]; then
    SH=/bin/sh
else
    SH=sh
fi
# tracing 默认输出 ANSI 颜色，重定向到文件后会影响 grep/展示
export NO_COLOR=1

# ---------------------------------------------------------------- 触发源
#
# 「谁把它拉起来的」是开关类问题的第一现场：真机上曾经出现「关掉插件→重启
# 路由器→自己又开了」，而日志里只有一句「启动成功」，看不出是开机钩子干的还是
# cron 干的。触发源用两种方式确定：
#   1) 显式环境变量 PHANTOM_TRIGGER（cron / 看门狗 / 安装脚本 / 页面）；
#   2) $0 是 init.d 里的软链时直接认出来（S98=开机、N98=nat-start）。
TRIGGER="${PHANTOM_TRIGGER:-}"
if [ -z "$TRIGGER" ]; then
    case "$0" in
        */init.d/S98*) TRIGGER="boot" ;;
        */init.d/N98*) TRIGGER="nat" ;;
    esac
fi
[ -n "$TRIGGER" ] || TRIGGER="user"
export PHANTOM_TRIGGER="$TRIGGER"

mkdir -p "${RUNTIME_DIR}/etc" 2>/dev/null
# 页面要读的两个文件必须能建出来；/tmp/upload 建不出来时退回 /tmp 并告警
for _d in "$(dirname "$LOG")" "$(dirname "$STATUS_JSON")"; do
    [ -d "$_d" ] || mkdir -p "$_d" 2>/dev/null
done

# 按绝对路径找外部命令。
# **本固件的 busybox 没有 `command -v`/`type`** —— 用它们只会得到
# "command: not found"，判断会静默失败（曾经让 DBUS 判定永远为假，
# 于是插件读到空配置、提交后永不启动）。
PHANTOM_BIN_DIRS="${PHANTOM_BIN_DIRS:-/bin /sbin /usr/bin /usr/sbin /koolshare/bin /opt/bin /usr/local/bin}"

cmd_path() {
    _c="$1"
    _dirs=$(printf "%s" "$PHANTOM_BIN_DIRS" | tr ":" " ")
    case "$_c" in
        /*) [ -x "$_c" ] && { printf '%s' "$_c"; return 0; } ;;
    esac
    # 搜索目录可用 PHANTOM_BIN_DIRS 覆盖（测试时把 mock 目录放最前）
    for _d in $_dirs; do
        if [ -x "$_d/$_c" ]; then
            printf '%s' "$_d/$_c"
            return 0
        fi
    done
    return 1
}

# 优先用 install.sh 探测好的绝对路径，其次现场找，最后退回裸命令名
DBUS="${PHANTOM_DBUS:-}"
[ -n "$DBUS" ] && [ -x "$DBUS" ] || DBUS=$(cmd_path dbus) || DBUS=dbus
SETSID="${PHANTOM_SETSID:-}"
[ -n "$SETSID" ] && [ -x "$SETSID" ] || SETSID=$(cmd_path setsid)
SSD="${PHANTOM_SSD:-}"
[ -n "$SSD" ] && [ -x "$SSD" ] || SSD=$(cmd_path start-stop-daemon)
CURL="${PHANTOM_CURL:-}"
[ -n "$CURL" ] && [ -x "$CURL" ] || CURL=$(cmd_path curl)
WGET="${PHANTOM_WGET:-}"
[ -n "$WGET" ] && [ -x "$WGET" ] || WGET=$(cmd_path wget)

if [ "${KS_MODE}" = "1" ] && "$DBUS" get ${module}_version >/dev/null 2>&1; then
    USE_DBUS=1
else
    USE_DBUS=0
fi

# ---------------------------------------------------------------- 生命周期互斥
#
# 页面提交、watchdog、cron 和 nat-start 都可能同时触发 stop/restart。两条
# restart 交错执行时，A 刚拉起的规则会被 B 的 cleanup 删掉，表现就是「进程
# 在跑但外网不通」。BusyBox 不一定有 flock，用 mkdir 的原子性做锁。
release_lifecycle_lock() {
    [ "${LOCK_HELD:-0}" = "1" ] || return 0
    _owner=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    [ "$_owner" = "$$" ] && rm -f "$LOCK_DIR/pid" 2>/dev/null
    rmdir "$LOCK_DIR" 2>/dev/null
    LOCK_HELD=0
    PHANTOM_LIFECYCLE_LOCK_HELD=0
}

acquire_lifecycle_lock() {
    [ "${LOCK_HELD:-0}" = "1" ] && return 0
    _tries=0
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        _owner=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        if [ -z "$_owner" ] || ! kill -0 "$_owner" 2>/dev/null; then
            rm -f "$LOCK_DIR/pid" 2>/dev/null
            rmdir "$LOCK_DIR" 2>/dev/null
            continue
        fi
        _tries=$((_tries + 1))
        if [ "$_tries" -ge 120 ]; then
            log_line "错误：等待生命周期锁超时（owner=${_owner:-未知}）"
            return 1
        fi
        sleep 0.1 2>/dev/null || sleep 1
    done
    echo "$$" >"$LOCK_DIR/pid"
    LOCK_HELD=1
    PHANTOM_LIFECYCLE_LOCK_HELD=1
    export PHANTOM_LIFECYCLE_LOCK_HELD
    trap 'release_lifecycle_lock' 0 1 2 15
    return 0
}

# ---------------------------------------------------------------- 配置读写

conf_get() {
    [ -f "$USER_CONF" ] || return 0
    sed -n "s/^$1='\(.*\)'\$/\1/p" "$USER_CONF" 2>/dev/null | head -n 1
}

# BusyBox sed 与 BSD sed 的 -i 语法不兼容，统一走临时文件
sed_inplace() {
    sed "$1" "$2" >"$2.sedtmp" 2>/dev/null && mv "$2.sedtmp" "$2" || rm -f "$2.sedtmp"
}

conf_set() {
    key="$1"
    val=$(printf '%s' "$2" | tr -d "'\"\`")
    [ -f "$USER_CONF" ] || { touch "$USER_CONF"; chmod 600 "$USER_CONF"; }
    # **sed 的替换串里 `\`、`&`、`|` 都有特殊含义**：`&` 会展开成整个匹配
    # （连接串里就带 `&`，如 `?psk=…&cipher=auto`，不转义会把整行配置写坏），
    # `\n` 会变成真换行（值被截断）。降级模式（无软件中心）配置就存在这个文件里，
    # 所以这里必须转义。追加分支不经过 sed，直接原样写。
    val_esc=$(printf '%s' "$val" | sed 's/[\\&|]/\\&/g')
    if grep -q "^${key}=" "$USER_CONF" 2>/dev/null; then
        sed_inplace "s|^${key}=.*|${key}='${val_esc}'|" "$USER_CONF"
    else
        echo "${key}='${val}'" >>"$USER_CONF"
    fi
}

get_cfg() {
    if [ "$USE_DBUS" = "1" ]; then
        "$DBUS" get "${module}_$1" 2>/dev/null
    else
        conf_get "$1"
    fi
}

set_cfg() {
    if [ "$USE_DBUS" = "1" ]; then
        "$DBUS" set "${module}_$1=$2" >/dev/null 2>&1
    else
        conf_set "$1" "$2"
    fi
}

# ---------------------------------------------------------------- 日志

log_line() {
    echo "【$(date '+%Y-%m-%d %H:%M:%S')】 $*" >>"$LOG" 2>/dev/null
    # PHANTOM_QUIET=1：被软件中心 POST 调用的路径不回显 stdout。
    # 那个请求的响应体被前端按 JSON 解析，混进文本会解析失败。
    [ "${PHANTOM_QUIET:-0}" = "1" ] || echo "$*"
}

# 带触发源的动作日志：start/stop 这类状态迁移一律用它，
# 以后再看日志就能回答「是开机钩子、cron、看门狗还是人点的」。
log_act() {
    log_line "[${TRIGGER}] $*"
}

# 「上次动作」里也带上触发源：页面第一眼就能看出这次是谁开的。
last_act_now() {
    printf '%s %s（%s）' "$1" "$(date '+%m-%d %H:%M:%S')" "$TRIGGER"
}

# ---------------------------------------------------------------- 软件中心回包
#
# httpdb 执行脚本后会**挂起那个 HTTP 请求**，直到脚本自己 POST 回
# `http://127.0.0.1:3030/_resp/<id>`（body 就是请求 id，前端拿它和
# `response.result == id` 比对判成功）。这正是 base.sh 里
# `http_response(){ curl -X POST -d "$ARG0" http://$LANIP:3030/_resp/$ID; }`
# 干的事。
#
# 不回包的后果在真机上实测过：页面一直转圈，最后弹「后台执行失败，请看日志页」，
# 而隧道其实什么都没做（fields 已落 dbus，看起来却像「提交失败」）。
# 所以回包必须在任何耗时动作**之前**发出，页面毫秒级返回，进度由状态文件呈现。
api_ack() {
    [ -n "${API_ID:-}" ] || return 0
    _port="${PHANTOM_HTTPDB_PORT:-3030}"
    _url="http://127.0.0.1:${_port}/_resp/${API_ID}"
    if [ -n "$CURL" ] && [ -x "$CURL" ]; then
        "$CURL" -s -m 5 -X POST -d "$API_ID" "$_url" >/dev/null 2>&1
    elif [ -n "$WGET" ] && [ -x "$WGET" ]; then
        "$WGET" -q -O - --post-data "$API_ID" "$_url" >/dev/null 2>&1
    fi
    return 0
}

# 把耗时动作放到完全脱离调用会话的后台执行。
#
# 为什么必须这样：软件中心是**同步执行**后台脚本的 —— POST /_api/ 会一直等到
# 脚本退出。而启动隧道要 stop(最多 3s) + sleep 3(等 Hello)，如果留在前台，
# 那个 HTTP 请求就长时间不返回、页面一直转圈；一旦脚本里有任何东西继续持有
# httpd 的输出管道（后台子进程继承 fd 是最常见的坑），请求甚至永远不返回 ——
# 现象就是「点提交后页面永久卡死」。
#
# **光重定向 fd 还不够，必须离开调用者的会话/进程组。**
# start 会拉起一个死循环的采样进程（phantom_status.sh），它永不退出；
# 只要它和 httpd 待在同一个进程组里，httpd 等自己那个组结束时就会一直等，
# 直到超时 —— POST 于是返回失败（前端弹「后台执行失败，请看日志页」），
# 更糟的是超时后 httpd 往往会直接干掉整个进程组，把正在正常工作的
# tunnel 进程一起带走，留下 ip rule/iptables 残留在内核里 → **全屋断网**。
#
# 本机 busybox **没有编 setsid applet**（`setsid: applet not found`），
# 但带了 start-stop-daemon（`-b` 后台化时会 setsid），所以三级回退。
detach_run() {
    # 必须传绝对路径：start-stop-daemon -b 会 chdir("/")，相对路径到那时就废了。
    _self="$0"
    case "$_self" in
        /*) ;;
        *) _self="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")" ;;
    esac
    if [ -n "$SSD" ]; then
        # -p 是必需的：不给 pidfile 时 ssd 会按可执行名判重，而 /bin/sh
        # 永远有进程在跑，它会直接报 "already running" 拒绝启动（实测）。
        # -b 让子进程进自己的**新进程组**、父进程立即退出（ppid=1），
        # 这才是躲开 httpd「等进程组」/「超时后杀进程组」的关键 ——
        # 本机没有 setsid，双 fork 也做不到换进程组。
        _ssdpid=/tmp/phantom_detach.pid
        rm -f "$_ssdpid"
        "$SSD" -S -b -p "$_ssdpid" -x "$SH" -- "$_self" "$1" >/dev/null 2>&1 </dev/null
    elif [ -n "$SETSID" ]; then
        "$SETSID" "$SH" "$_self" "$1" >/dev/null 2>&1 </dev/null &
    else
        ( ( "$SH" "$_self" "$1" >/dev/null 2>&1 </dev/null & ) & )
    fi
    return 0
}

# JFFS/tmpfs 空间有限，日志必须截断（500 行 / 256KB）
trim_log() {
    [ -f "$LOG" ] || return 0
    # **必须原地覆盖，不能用 mv 轮换。**
    # 运行中的 phantom 进程是带着日志 fd 一直写（`>>"$LOG"`）的：一旦用
    # `mv 新文件 $LOG` 换掉 inode，它之后所有的输出都会写进一个没人引用的旧文件 ——
    # 页面和 SSH 都再也看不到隧道日志（只有重启隧道才恢复）。
    # 真机上踩过：清日志/截断之后，日志页停在「配置已保存…」，隧道却在满速跑。
    # `cat > "$LOG"` 是截断同一个 inode，append 语义保持不变。
    local lines=$(wc -l <"$LOG" 2>/dev/null | tr -d ' ')
    if [ -n "$lines" ] && [ "$lines" -gt 500 ] 2>/dev/null; then
        if tail -n 500 "$LOG" >"${LOG}.tmp" 2>/dev/null; then
            cat "${LOG}.tmp" >"$LOG" 2>/dev/null
        fi
        rm -f "${LOG}.tmp" 2>/dev/null
    fi
    local bytes=$(wc -c <"$LOG" 2>/dev/null | tr -d ' ')
    if [ -n "$bytes" ] && [ "$bytes" -gt 262144 ] 2>/dev/null; then
        if tail -c 200000 "$LOG" >"${LOG}.tmp" 2>/dev/null; then
            cat "${LOG}.tmp" >"$LOG" 2>/dev/null
        fi
        rm -f "${LOG}.tmp" 2>/dev/null
    fi
}

# ---------------------------------------------------------------- 字段校验

is_ip() {
    printf '%s' "$1" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
}

# 国内解析器池的默认值（阿里 223.5.5.5 / 腾讯 119.29.29.29 / 百度 180.76.76.76）。
# install.sh 也会写进 dbus，这里再兜一次底：页面把输入框清空也不该让
# dns_direct 变成空字符串（那会让 DNS 代理直接起不来）。
PHANTOM_DNS_POOL_DEFAULT="223.5.5.5:53,119.29.29.29:53,180.76.76.76:53"

# 把用户填的「国内解析器池」洗成 `ip:port,ip:port`。
# 必须过滤：这段文本会被写进 TOML，一个引号就能把整个配置文件写坏；
# 同时顺手支持空格/分号分隔与省略端口（默认 53）。
sanitize_dns_pool() {
    _pool_in="$1"
    _pool_out=""
    _oldifs="$IFS"
    IFS=' ,;'
    # shellcheck disable=SC2086
    set -- $_pool_in
    IFS="$_oldifs"
    for _entry in "$@"; do
        [ -n "$_entry" ] || continue
        _host="${_entry%%:*}"
        _port="${_entry##*:}"
        [ "$_port" = "$_entry" ] && _port="53"
        case "$_port" in ''|*[!0-9]*) continue ;; esac
        [ "$_port" -ge 1 ] 2>/dev/null && [ "$_port" -le 65535 ] 2>/dev/null || continue
        is_ip "$_host" || continue
        _pool_out="${_pool_out}${_pool_out:+,}${_host}:${_port}"
    done
    printf '%s' "$_pool_out"
}

# URI 里的 host 必须是 IP：phantom 的 server.address 直接 parse::<SocketAddr>()，
# 不做 DNS 解析，填域名会在启动时报 Invalid server address。
uri_hostport() {
    s="${1#phantom://}"
    s="${s#*@}"
    s="${s%%\?*}"
    s="${s%%#*}"
    printf '%s' "$s"
}

resolve_host() {
    host="$1"
    if is_ip "$host"; then
        printf '%s' "$host"
        return 0
    fi
    ip=$(nslookup "$host" 2>/dev/null | awk '/^Address[ :]/ {print $NF}' | tail -n 1)
    if is_ip "$ip"; then
        printf '%s' "$ip"
        return 0
    fi
    printf '%s' "$host"
    return 1
}

# 把 URI 里的 host:port 换掉（保留公钥与 query）
uri_with_hostport() {
    uri="$1"
    newhp="$2"
    scheme_user="${uri%%@*}@"
    rest="${uri#*@}"
    query=""
    case "$rest" in *\?*) query="?${rest#*\?}"; rest="${rest%%\?*}" ;; esac
    frag=""
    case "$query" in *#*) frag="#${query#*#}"; query="${query%%#*}" ;; esac
    printf '%s%s%s%s' "$scheme_user" "$newhp" "$query" "$frag"
}

# 设置/移除 proto 参数（tcp 是默认值，显式移除即可）
uri_with_proto() {
    uri="$1"
    proto="$2"
    base="${uri%%\?*}"
    query=""
    case "$uri" in *\?*) query="${uri#*\?}" ;; esac
    frag=""
    case "$query" in *#*) frag="#${query#*#}"; query="${query%%#*}" ;; esac

    newq=""
    oldifs="$IFS"
    IFS='&'
    for kv in $query; do
        case "$kv" in proto=*) continue ;; esac
        [ -n "$kv" ] && newq="${newq}&${kv}"
    done
    IFS="$oldifs"
    [ "$proto" = "quic" ] && newq="${newq}&proto=quic"
    newq=$(printf '%s' "$newq" | sed 's/^&//')

    out="$base"
    [ -n "$newq" ] && out="${out}?${newq}"
    [ -n "$frag" ] && out="${out}${frag}"
    printf '%s' "$out"
}

# 日志/诊断只展示 URI 的结构，不展示任何认证材料。除了 phantom:// 公钥，
# 查询串里的 psk 等参数也同样是秘密；历史版本只打码公钥，真机日志曾因此
# 留下完整 PSK。
redact_uri() {
    _uri_redacted=$(printf '%s' "$1" | sed 's|^\(phantom://\)[^@]*@|\1***@|')
    for _secret_key in psk password token secret key; do
        _uri_redacted=$(printf '%s' "$_uri_redacted" \
            | sed "s|\([?&]\)${_secret_key}=[^&#]*|\1${_secret_key}=***|g")
    done
    printf '%s' "$_uri_redacted"
}

# 域名白字符过滤：只保留 [a-z0-9.-_*]，其余丢弃，避免脏数据进入白名单文件
sanitize_domain() {
    printf '%s' "$1" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9._*-]//g'
}

# ---------------------------------------------------------------- 生成配置

write_domains() {
    wl=$(get_cfg whitelist)
    # **dbus 存不了多行文本。** 页面虽然会先把多行折成一行逗号分隔，但历史值里
    # 可能已经躺着字面 "\n"（httpdb 不处理 JSON 转义，`"a.com\nb.com"` 会被原样
    # 落库成 a.com\nb.com 这 4 个可见字符）。只按逗号切就会得到
    # 「github.comnjetbrains.com」这种垃圾域名并被写进白名单文件，所以这里把
    # 字面 \n、逗号、空格、制表、换行统一当分隔符再切。
    wl=$(printf '%s' "$wl" | sed 's/\\n/ /g' | tr ',\t\r\n' '    ' | tr -s ' ')
    : >"$DOMAINS_FILE" 2>/dev/null
    oldifs="$IFS"
    IFS=' '
    for d in $wl; do
        d=$(sanitize_domain "$d")
        [ -n "$d" ] && echo "$d" >>"$DOMAINS_FILE"
    done
    IFS="$oldifs"
    chmod 644 "$DOMAINS_FILE" 2>/dev/null
    return 0
}

write_toml() {
    mode=$(get_cfg mode)
    builtin_wl=$(get_cfg builtin_wl)
    [ -n "$mode" ] || mode="smart"
    [ -n "$builtin_wl" ] || builtin_wl="1"
    # TOML 只认 true/false，dbus 里存的是 1/0
    if [ "$builtin_wl" = "1" ]; then
        builtin_flag="true"
    else
        builtin_flag="false"
    fi

    # 直连解析器池：页面上的文本框 → 洗成 ip:port 列表 → TOML。
    # 结果为空（没填/全填错）时用内置三家，绝不让 dns_direct 变成空串。
    DNS_DIRECT=$(sanitize_dns_pool "$(get_cfg dns_direct)")
    [ -n "$DNS_DIRECT" ] || DNS_DIRECT="$PHANTOM_DNS_POOL_DEFAULT"

    cat >"$CONF_FILE" <<EOF
# 由 phantom_config.sh 自动生成，勿手工编辑。
# 服务器地址来自 dbus 的 phantom_uri，由 --server 传入并覆盖 servers 段，
# 所以这里不写 servers 段，避免两处不一致。
[client]
listen = "127.0.0.1:1080"
dns = "8.8.8.8:53"
# 国内解析器池：逗号分隔、按优先级排列。phantom 在 900ms 没有应答时自动换
# 下一台，连续 3 次超时的那台会被冷落 60 秒 —— 某家 DNS 抽风时不会整屋解析失败。
# 页面上的「国内解析器池」文本框就是改这一行；留空则退回三家内置默认。
dns_direct = "${DNS_DIRECT}"
mode = "${mode}"
metrics_listen = "127.0.0.1:9150"

[failover]
health_check_interval = 5
health_check_timeout = 5
failover_threshold = 2
graceful_migration = true

[hello]
timeout = 10

[rules]
builtin_proxy_whitelist = ${builtin_flag}
final_action = "direct"
EOF
    chmod 600 "$CONF_FILE" 2>/dev/null
    return 0
}

build_args() {
    tun_name=$(get_cfg tun_name);     [ -n "$tun_name" ] || tun_name="phantom0"
    tun_addr=$(get_cfg tun_addr);     [ -n "$tun_addr" ] || tun_addr="10.7.0.1/24"
    table=$(get_cfg table);           [ -n "$table" ] || table="200"
    lan_if=$(get_cfg lan_if);         [ -n "$lan_if" ] || lan_if="br0"
    dns_hijack=$(get_cfg dns_hijack); [ -n "$dns_hijack" ] || dns_hijack="1"
    case "$(get_cfg gateway_mode)" in
        relay|tun-relay) gw_mode="relay" ;;
        *)               gw_mode="kernel-split" ;;
    esac

    set -- client -c "$CONF_FILE" --server "$1" \
        --tun --tun-name "$tun_name" --tun-addr "$tun_addr" \
        --gateway --table "$table" --gateway-mode "$gw_mode"
    for iface in $lan_if; do
        set -- "$@" --lan-interface "$iface"
    done
    if [ "$dns_hijack" != "1" ]; then
        set -- "$@" --no-lan-dns-hijack
    fi
    printf '%s\n' "$*"
}

# ---------------------------------------------------------------- 进程管理

is_running() {
    _p=$(resolve_phantom_pid)
    if [ -n "$_p" ] && pid_is_phantom "$_p"; then
        # 无 pidfile 的孤儿进程被找到后先接管，stop 才能杀掉真实 PID。
        [ "$(cat "$PIDFILE" 2>/dev/null)" = "$_p" ] || echo "$_p" >"$PIDFILE"
        return 0
    fi
    return 1
}

pid_is_phantom() {
    _pid="$1"
    case "$_pid" in ''|*[!0-9]*) return 1 ;; esac
    _cmd=$(tr '\000' ' ' <"/proc/$_pid/cmdline" 2>/dev/null)
    if [ -z "$_cmd" ]; then
        _cmd=$(ps -p "$_pid" -o command= 2>/dev/null)
    fi
    # Only inspect the first three argv entries. A wrapper shell such as
    # `sh -c 'echo phantom client; sleep 30'` has those words later in argv[2]
    # but is not the tunnel; substring matching used to kill the SSH shell
    # that invoked stop/start.
    # shellcheck disable=SC2086
    set -- $_cmd
    case "${1:-}" in
        "$BIN"|phantom) [ "${2:-}" = "client" ] && return 0 ;;
        */sh|sh)
            case "${2:-}" in
                "$BIN"|phantom) [ "${3:-}" = "client" ] && return 0 ;;
            esac
            ;;
    esac
    return 1
}

pid_is_status_loop() {
    _pid="$1"
    case "$_pid" in ''|*[!0-9]*) return 1 ;; esac
    _cmd=$(tr '\000' ' ' <"/proc/$_pid/cmdline" 2>/dev/null)
    if [ -z "$_cmd" ]; then
        _cmd=$(ps -p "$_pid" -o command= 2>/dev/null)
    fi
    case "$_cmd" in *"phantom_status.sh"*) return 0 ;; esac
    return 1
}

find_phantom_pids() {
    if [ -d /proc ]; then
        for _d in /proc/[0-9]*; do
            _p=${_d##*/}
            pid_is_phantom "$_p" && echo "$_p"
        done
        return 0
    fi
    ps -A -o pid= -o command= 2>/dev/null | while read -r _p _cmd; do
        case "$_cmd" in *"phantom client"*) echo "$_p" ;; esac
    done
}

resolve_phantom_pid() {
    _p=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$_p" ] && pid_is_phantom "$_p"; then
        printf '%s' "$_p"
        return 0
    fi
    if [ -f "$PIDFILE" ]; then
        log_line "清理陈旧 pidfile：${_p:-空} 不是 phantom 进程"
        rm -f "$PIDFILE" 2>/dev/null
    fi
    _p=$(find_phantom_pids | head -n 1)
    [ -n "$_p" ] && printf '%s' "$_p"
}

# metrics 是「隧道真的在工作」的唯一活证据。
fetch_metrics() {
    _url="http://127.0.0.1:${PHANTOM_METRICS_PORT:-9150}/metrics"
    if [ -n "$CURL" ]; then
        "$CURL" -s --max-time 2 "$_url" 2>/dev/null
    elif [ -n "$WGET" ]; then
        "$WGET" -q -O - -T 2 "$_url" 2>/dev/null
    fi
}

# **进程「活着」不等于「在工作」。**
# 隧道卡死（上游断开、relay 阻塞）时进程往往还会留在 ps 里，kill -0 照样成功，
# 但它已经不再转发任何包 —— 而它装的 ip rule / iptables 还指着 tun，
# 于是整个 LAN 的流量全灌进一个黑洞。表现出来就是「插件显示正在运行，
# 但全屋断网」，而且 start 会认为「已在运行」直接跳过，watchdog 也认为健康，
# 谁都不会去救它。所以健康判定必须带 metrics 探测。
is_healthy() {
    is_running || return 1
    _body=$(fetch_metrics 2>/dev/null)
    [ -n "$_body" ]
}

# 状态文件始终存在（内容是合法的「未运行」文档），
# 页面第一次轮询就是 200，不会刷一屏 404
write_zero_status() {
    # ts 用当前时间而不是 0：页面靠「ts 是否继续推进」判断采样进程死没死，
    # 而这份「已停止」是刚刚真实写下的，不该被当成过期数据。
    # rules/proc/trigger 一并给全，页面的「期望/实际」核对才有依据。
    printf '%s\n' \
        "{\"ts\":$(date +%s),\"running\":0,\"up_rate\":0,\"down_rate\":0,\"total_up\":0,\"total_down\":0,\"udp_up\":0,\"udp_down\":0,\"conns\":0,\"direct\":0,\"proxy\":0,\"cpu\":0,\"gw\":\"-\",\"ipset\":0,\"fd\":0,\"fdl\":0,\"rules\":0,\"proc\":0,\"trigger\":\"\",\"residual\":\"\",\"last_act\":\"$(get_cfg last_act | tr -d '\"')\"}" \
        >"$STATUS_JSON" 2>/dev/null
    chmod 644 "$STATUS_JSON" 2>/dev/null
}

load_active_snapshot() {
    ACTIVE_LAN_IF=""
    ACTIVE_TABLE=""
    ACTIVE_TUN_NAME=""
    ACTIVE_DNS_SENTINEL=""
    if [ -f "$ACTIVE_SNAPSHOT" ]; then
        . "$ACTIVE_SNAPSHOT" 2>/dev/null
    fi
}

write_active_snapshot() {
    _lan=$(get_cfg lan_if); [ -n "$_lan" ] || _lan="br0"
    _table=$(get_cfg table); [ -n "$_table" ] || _table="200"
    _tun=$(get_cfg tun_name); [ -n "$_tun" ] || _tun="phantom0"
    _sentinel=$(sed -n 's/^dns = "\([0-9.]*\):53"$/\1/p' "$CONF_FILE" 2>/dev/null | head -n 1)
    [ -n "$_sentinel" ] || _sentinel="8.8.8.8"
    # `tr -d '\n'` 在部分 BusyBox 上会把字母 n/r 也当成删除集合，曾把
    # `phantom0` 写成 `phatom0`。这里改成白名单过滤。
    _safe_lan=$(printf '%s' "$_lan" | tr -cd 'A-Za-z0-9._- ')
    _safe_table=$(printf '%s' "$_table" | tr -cd '0-9')
    _safe_tun=$(printf '%s' "$_tun" | tr -cd 'A-Za-z0-9._-')
    _safe_sentinel=$(printf '%s' "$_sentinel" | tr -cd '0-9.')
    cat >"${ACTIVE_SNAPSHOT}.tmp" 2>/dev/null <<EOF
ACTIVE_LAN_IF='${_safe_lan}'
ACTIVE_TABLE='${_safe_table}'
ACTIVE_TUN_NAME='${_safe_tun}'
ACTIVE_DNS_SENTINEL='${_safe_sentinel}'
EOF
    [ -s "${ACTIVE_SNAPSHOT}.tmp" ] && mv "${ACTIVE_SNAPSHOT}.tmp" "$ACTIVE_SNAPSHOT"
    chmod 600 "$ACTIVE_SNAPSHOT" 2>/dev/null
}

cleanup_rules_for() {
    lan_if="$1"
    table="$2"
    tun_name="$3"
    sentinel="$4"
    [ -n "$lan_if" ] || return 0
    [ -n "$table" ] || table="200"
    [ -n "$tun_name" ] || tun_name="phantom0"
    [ -n "$sentinel" ] || sentinel="8.8.8.8"
    for iface in $lan_if; do
        while ip rule del iif "$iface" lookup "$table" 2>/dev/null; do :; done
        while ip rule del iif "$iface" lookup main 2>/dev/null; do :; done
        # --gateway 还会给私网/组播地址装「直连例外」，进程异常死亡时同样会残留
        for net in 0.0.0.0/8 10.0.0.0/8 127.0.0.0/8 169.254.0.0/16 \
                   172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4; do
            while ip rule del to "$net" iif "$iface" lookup main 2>/dev/null; do :; done
        done
    done
    ip route flush table "$table" 2>/dev/null

    # `iptables -D` 是**按完整规范匹配**的：`--set-xmark 0x1/0x1` 与旧写法
    # `--set-mark 1`（等价于 `0x1/0xffffffff`）掩码不同，删不掉对方。所以每种
    # 规则都按「带掩码（新）→ 无掩码（旧）」各删一遍，升级路径才不留残渣。
    # 带掩码是必须的：固件 QoS 会往同一个 mark 写自己的位，不带掩码既会抹掉
    # 固件那几位，`--restore-mark` 恢复出来的值也不再等于 1（详见 gateway.rs）。
    #
    # 文本形态也要对齐：gateway.rs 用 `{:#x}` 输出（`0x1/0x1`），老版本用的是
    # 十进制 `--set-mark 1`。写成十进制会跟新规则的文本对不上、删不掉。
    fw_dec="${PHANTOM_FWMARK:-1}"
    mark_mask=$(printf '0x%x' "$fw_dec" 2>/dev/null)
    [ -n "$mark_mask" ] || mark_mask="0x1"
    mark_spec="${mark_mask}/${mark_mask}"
    del_mangle() {
        while iptables -t mangle -D PREROUTING "$@" 2>/dev/null; do :; done
    }
    for iface in $lan_if; do
        while iptables -D FORWARD -i "$iface" -o "$tun_name" -j ACCEPT 2>/dev/null; do :; done
        while iptables -D FORWARD -i "$tun_name" -o "$iface" -j ACCEPT 2>/dev/null; do :; done
        for proto in udp tcp; do
            while iptables -t nat -D PREROUTING -i "$iface" -p "$proto" --dport 53 \
                -j DNAT --to-destination "${sentinel}:53" 2>/dev/null; do :; done
            del_mangle -i "$iface" -p "$proto" --dport 53 -j MARK --set-xmark "$mark_spec"
            del_mangle -i "$iface" -p "$proto" --dport 53 -j MARK --set-mark "$fw_dec"
        done
        # kernel-split 的内核侧对象：mangle 标记规则、fwmark 路由规则、ipset。
        # 进程正常退出时由它自己回滚；被 SIGKILL / OOM 时不会，全部在这里兜底。
        ipset_name="${PHANTOM_IPSET:-phantom_proxy}"
        del_mangle -i "$iface" -m set --match-set "$ipset_name" dst -j MARK --set-xmark "$mark_spec"
        del_mangle -i "$iface" -m set --match-set "$ipset_name" dst -j MARK --set-mark "$fw_dec"
        # connmark 形态（只标记新连接）的规则同样要兜底清掉：
        # 残留的 restore-mark 会让"本来直连"的连接继续被旧 mark 影响路由。
        del_mangle -i "$iface" -m conntrack --ctstate NEW -m set --match-set "$ipset_name" dst \
            -j MARK --set-xmark "$mark_spec"
        del_mangle -i "$iface" -m conntrack --ctstate NEW -m set --match-set "$ipset_name" dst \
            -j MARK --set-mark "$fw_dec"
        del_mangle -i "$iface" -m conntrack --ctstate NEW -m set --match-set "$ipset_name" dst \
            -j CONNMARK --save-mark --nfmask "$mark_mask" --ctmask "$mark_mask"
        del_mangle -i "$iface" -m conntrack --ctstate NEW -m set --match-set "$ipset_name" dst \
            -j CONNMARK --save-mark
        # 最早那版把 MARK 与 CONNMARK 串在一条规则里（老 iptables 根本装不上）
        del_mangle -i "$iface" -m conntrack --ctstate NEW -m set --match-set "$ipset_name" dst \
            -j MARK --set-mark "$fw_dec" -j CONNMARK --save-mark
        del_mangle -i "$iface" -m conntrack --ctstate ESTABLISHED,RELATED \
            -j CONNMARK --restore-mark --nfmask "$mark_mask" --ctmask "$mark_mask"
        del_mangle -i "$iface" -m conntrack --ctstate ESTABLISHED,RELATED -j CONNMARK --restore-mark
    done
    # 掩码形态（当前）与无掩码形态（旧包）都清。
    while ip rule del fwmark "$mark_spec" lookup "$table" 2>/dev/null; do :; done
    while ip rule del fwmark "$fw_dec" lookup "$table" 2>/dev/null; do :; done
    return 0
}

cleanup_rules() {
    current_lan=$(get_cfg lan_if); [ -n "$current_lan" ] || current_lan="br0"
    current_table=$(get_cfg table); [ -n "$current_table" ] || current_table="200"
    current_tun=$(get_cfg tun_name); [ -n "$current_tun" ] || current_tun="phantom0"
    current_sentinel=$(sed -n 's/^dns = "\([0-9.]*\):53"$/\1/p' "$CONF_FILE" 2>/dev/null | head -n 1)
    [ -n "$current_sentinel" ] || current_sentinel="8.8.8.8"

    load_active_snapshot
    log_line "清理转发面：current=${current_lan}/${current_tun}/${current_table} active=${ACTIVE_LAN_IF:-none}/${ACTIVE_TUN_NAME:-none}/${ACTIVE_TABLE:-none}"
    cleanup_rules_for "$current_lan" "$current_table" "$current_tun" "$current_sentinel"
    if [ -n "${ACTIVE_LAN_IF:-}" ] \
       && { [ "$ACTIVE_LAN_IF" != "$current_lan" ] \
            || [ "$ACTIVE_TABLE" != "$current_table" ] \
            || [ "$ACTIVE_TUN_NAME" != "$current_tun" ]; }; then
        cleanup_rules_for "$ACTIVE_LAN_IF" "${ACTIVE_TABLE:-200}" \
            "${ACTIVE_TUN_NAME:-phantom0}" "${ACTIVE_DNS_SENTINEL:-8.8.8.8}"
    fi
    ipset destroy "${PHANTOM_IPSET:-phantom_proxy}" 2>/dev/null
    rm -f "$ACTIVE_SNAPSHOT" 2>/dev/null
    return 0
}

# ---------------------------------------------------------------- DoH 拦截

# 默认开启。域名分流的前提是"客户端真的来问路由器要 IP"；浏览器开了安全 DNS
# （DoH）、手机开了 Private DNS（DoT）之后，解析绕开路由器，被墙域名的 IP 就
# 永远进不了 ipset，那些站点会表现为"直连失败"。这里把已知的加密 DNS 端点拦掉，
# 逼客户端回落到系统 DNS（也就是路由器）。代价：这些解析器的网页版(如 1.1.1.1)
# 也打不开 —— 页面上的开关可以随时关掉恢复。
DOH_RESOLVER_IPS="1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 \
208.67.222.222 208.67.220.220 94.140.14.14 94.140.15.15 185.228.168.9 185.228.169.9 \
76.76.2.0 76.76.10.0"

insert_once() {
    iptables -C "$@" 2>/dev/null && return 0
    iptables -I "$@" 2>/dev/null
}

apply_doh_block() {
    lan_if=$(get_cfg lan_if); [ -n "$lan_if" ] || lan_if="br0"
    for iface in $lan_if; do
        # DoT（853）先拦：手机 Private DNS 走这条，命中即回落。
        insert_once FORWARD -i "$iface" -p tcp --dport 853 -j REJECT
        insert_once FORWARD -i "$iface" -p udp --dport 853 -j REJECT
        for ip in $DOH_RESOLVER_IPS; do
            # tcp-reset 让浏览器立刻失败并回落，而不是等超时。
            insert_once FORWARD -i "$iface" -d "$ip" -p tcp --dport 443 \
                -j REJECT --reject-with tcp-reset
        done
    done
    return 0
}

remove_doh_block_for() {
    for iface in $1; do
        while iptables -D FORWARD -i "$iface" -p tcp --dport 853 -j REJECT 2>/dev/null; do :; done
        while iptables -D FORWARD -i "$iface" -p udp --dport 853 -j REJECT 2>/dev/null; do :; done
        for ip in $DOH_RESOLVER_IPS; do
            while iptables -D FORWARD -i "$iface" -d "$ip" -p tcp --dport 443 \
                -j REJECT --reject-with tcp-reset 2>/dev/null; do :; done
        done
    done
    return 0
}

remove_doh_block() {
    lan_if=$(get_cfg lan_if); [ -n "$lan_if" ] || lan_if="br0"
    load_active_snapshot
    remove_doh_block_for "$lan_if"
    if [ -n "${ACTIVE_LAN_IF:-}" ] && [ "$ACTIVE_LAN_IF" != "$lan_if" ]; then
        remove_doh_block_for "$ACTIVE_LAN_IF"
    fi
    return 0
}

stop_status_loop() {
    if [ -f "$STATUS_PIDFILE" ]; then
        spid=$(cat "$STATUS_PIDFILE" 2>/dev/null)
        pid_is_status_loop "$spid" && kill "$spid" 2>/dev/null
        rm -f "$STATUS_PIDFILE"
    fi
    return 0
}

stop() {
    stop_status_loop
    remove_doh_block
    if ! is_running; then
        rm -f "$PIDFILE"
        log_act "服务未运行"
        # 这里**不能提前 return**：进程可能早就崩了/被 OOM 杀了，
        # 它装的 ip rule / iptables 不会自己消失 —— 那正是「全屋断网」的形态。
        cleanup_rules
        set_cfg run_trigger ""
        set_cfg last_act "$(last_act_now 已停止)"
        write_zero_status
        # 关掉之后必须顺手把「定时重启」摘掉，否则明天 4:30 它会自己再开回来
        # （真机实测过：日志里 04:30:02 服务已停止 → 04:30:06 启动成功）。
        register_cron
        return 0
    fi
    pid=$(cat "$PIDFILE" 2>/dev/null)
    # SIGTERM 会让 run_tun 正常返回，Gateway 的 Drop 才会回滚 ip rule/iptables
    kill "$pid" 2>/dev/null
    # 最多等 3 秒：这段等待会直接变成软件中心 POST 的响应时间
    # （页面虽然已改成异步，但等待越短体验越好）。
    i=0
    while [ $i -lt 30 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        log_act "进程未在 3s 内退出，发送 SIGKILL"
        kill -9 "$pid" 2>/dev/null
    fi
    rm -f "$PIDFILE"
    # 无条件再清一次：优雅退出时由被控进程自己回滚是理想情况，
    # 但它卡死/被 SIGKILL 时就回滚不了，规则会永久留在内核里。
    cleanup_rules
    log_act "服务已停止"
    set_cfg run_trigger ""
    set_cfg last_act "$(last_act_now 已停止)"
    write_zero_status
    register_cron
    return 0
}

kill_unmanaged_phantoms() {
    _kept=""
    for _p in $(find_phantom_pids); do
        [ "$_p" = "$$" ] && continue
        _kept="${_kept}${_kept:+,}${_p}"
        kill "$_p" 2>/dev/null
    done
    [ -n "$_kept" ] || return 0
    log_act "清理无 pidfile 的 phantom 实例：${_kept}"
    _n=0
    while [ "$_n" -lt 20 ]; do
        _alive=""
        for _p in $(printf '%s' "$_kept" | tr ',' ' '); do
            kill -0 "$_p" 2>/dev/null && _alive="$_alive $_p"
        done
        [ -z "$_alive" ] && return 0
        sleep 0.1 2>/dev/null || sleep 1
        _n=$((_n + 1))
    done
    for _p in $_alive; do kill -9 "$_p" 2>/dev/null; done
    return 0
}

start() {
    # **关就是关。**
    # 开机钩子（init.d/S98 → ks-wan-start.sh start）、cron 的定时重启、看门狗都会
    # 走到这里；如果 start 不看总开关，「关掉插件→重启路由器」就会自己开回来，
    # 用户永远说不清到底关没关。唯一例外是 start_force（安装脚本与 SSH 排障）。
    if [ "${FORCE_START:-0}" != "1" ] && [ "$(get_cfg enable)" != "1" ]; then
        log_act "插件处于关闭状态，忽略 start"
        set_cfg last_act "$(last_act_now 已关闭，忽略启动)"
        return 0
    fi
    if is_running; then
        if is_healthy; then
            # 早退也必须补写 last_act / 拉起采样 / 同步定时任务：
            # 页面读的是 last_act，这里不写，页面就永远停在「正在启动…」，
            # 前端等不到结果 → 报「后台执行失败」，而隧道其实一直是好的。
            log_act "服务已在运行且健康（pid $(cat "$PIDFILE" 2>/dev/null)）"
            set_cfg last_act "$(last_act_now 已启动)"
            start_status_loop
            register_cron
            return 0
        fi
        # 进程还在但 metrics 不通 = 僵死。它劫持的规则还指着 tun，
        # 必须先彻底拆掉（stop 会清 ip rule/iptables）再重新拉起，
        # 否则只是在黑洞上再叠一个。
        log_act "检测到进程僵死（metrics 无响应），强制重启"
        stop
    else
        # pidfile 可能陈旧，也可能被手工删掉后留下孤儿。启动前先把这些
        # 「看得见/看不见的旧实例」和内核残留收干净，避免第二条隧道撞上
        # 端口/TUN，或新规则被旧 cleanup 反手删掉。
        stop_status_loop
        kill_unmanaged_phantoms
        rm -f "$PIDFILE" 2>/dev/null
        cleanup_rules
        write_zero_status
    fi
    if [ ! -x "$BIN" ]; then
        log_act "错误：二进制不存在或不可执行：$BIN"
        set_cfg last_act "$(last_act_now 启动失败：缺少二进制)"
        return 1
    fi

    uri=$(get_cfg uri)
    if [ -z "$uri" ]; then
        log_act "错误：未配置连接串（phantom_uri）"
        set_cfg last_act "$(last_act_now 启动失败：未配置连接串)"
        return 1
    fi
    case "$uri" in
        phantom://*) ;;
        *)
            log_act "错误：连接串必须以 phantom:// 开头"
            set_cfg last_act "$(last_act_now 启动失败：连接串格式错误)"
            return 1
            ;;
    esac

    # 域名必须解析成 IP（phantom 不做 DNS 解析）
    hp=$(uri_hostport "$uri")
    host="${hp%:*}"
    port="${hp##*:}"
    if [ -n "$host" ] && ! is_ip "$host"; then
        ip=$(resolve_host "$host")
        if [ -n "$ip" ] && [ "$ip" != "$host" ]; then
            log_line "服务端域名 ${host} 解析为 ${ip}"
            uri=$(uri_with_hostport "$uri" "${ip}:${port}")
            set_cfg uri "$uri"
        else
            log_line "警告：无法解析 ${host}，直接用域名启动很可能失败（请改为填写 IP）"
        fi
    fi

    proto=$(get_cfg protocol)
    [ -n "$proto" ] || proto="tcp"
    uri=$(uri_with_proto "$uri" "$proto")

    # 连接串含密钥，日志里只留 host 部分
    safe_uri=$(redact_uri "$uri")
    log_act "启动 Phantom（模式 $(get_cfg mode)，协议 ${proto}，服务端 ${safe_uri}）"

    write_toml
    write_domains

    # OpenVPN 会在 Asuswrt 上带出 tun 模块，这里兜底加载一次
    [ -c /dev/net/tun ] || modprobe tun 2>/dev/null
    if [ ! -c /dev/net/tun ]; then
        log_act "错误：/dev/net/tun 不可用（请在 Web UI 开一次 OpenVPN 客户端或 insmod tun）"
        set_cfg last_act "$(last_act_now 启动失败：TUN 不可用)"
        return 1
    fi

    log_level=$(get_cfg log_level)
    [ -n "$log_level" ] || log_level="warn"

    # 每个活跃连接在用户态都要占一个上游 socket；固件默认软上限只有 1024，
    # 晚上人多时会被 EMFILE 打满（表现：新连接莫名其妙打不开，白天又正常）。
    ulimit -n 16384 2>/dev/null

    # 启动前环境快照。开机阶段 NTP 往往还没同步，插件日志里会出现
    # 【2018-05-05 …】这种时间戳并与后面的正常时间交错，很容易被误读成
    # "日志乱序/时间穿越"。这一行把当时的真实 date 与 uptime 固定下来，
    # 事后一眼就能看出那几条是"时钟还没校准"而不是出了问题。
    log_line "—— 启动环境：date=$(date '+%Y-%m-%d %H:%M:%S') uptime=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)s trigger=${TRIGGER} enable=$(get_cfg enable) ——"

    ARGS=$(build_args "$uri")
    RUST_LOG="$log_level" \
    PHANTOM_PROXY_DOMAINS="$DOMAINS_FILE" \
    NO_COLOR=1 \
    "$BIN" $ARGS >>"$LOG" 2>&1 &
    echo $! >"$PIDFILE"

    # Hello 校验在装路由规则之前，给 3s 让失败能在这里暴露
    sleep 3
    if is_running; then
        log_act "启动成功（pid $(cat "$PIDFILE" 2>/dev/null)）"
        write_active_snapshot
        set_cfg run_trigger "$TRIGGER"
        set_cfg last_act "$(last_act_now 已启动)"
        start_status_loop
        register_cron
        if [ "$(get_cfg block_doh)" != "0" ]; then
            apply_doh_block
            log_act "已拦截 LAN 侧加密 DNS（DoT/DoH），保证域名分流可学习（可在页面关闭）"
        fi
        return 0
    fi

    rm -f "$PIDFILE"
    log_act "启动失败，最近日志："
    tail -n 15 "$LOG" 2>/dev/null | while read -r l; do log_line "  $l"; done
    set_cfg last_act "$(last_act_now 启动失败，请看日志)"
    return 1
}

start_status_loop() {
    [ -f "${SCRIPTS_DIR}/${module}_status.sh" ] || return 0
    stop_status_loop
    "$SH" "${SCRIPTS_DIR}/${module}_status.sh" >/dev/null 2>&1 &
    echo $! >"$STATUS_PIDFILE"
    return 0
}

restart() {
    # restart 同样受总开关门控：cron 的定时重启是「自己开回来」的第二条路径，
    # 关掉插件后它必须只负责把残留清干净，而不是把隧道重新拉起来。
    if [ "${FORCE_START:-0}" != "1" ] && [ "$(get_cfg enable)" != "1" ]; then
        log_act "插件处于关闭状态，忽略 restart（改为确保停止）"
        stop
        return 0
    fi
    stop
    sleep 1
    start
}

# ---------------------------------------------------------------- nat-start 兜底

# 转发面规则是否还在（ip rule + iptables 转发/DNS 劫持）。
# Asuswrt 在 nat-start 会重建 iptables，进程却还在跑 —— 那时插件显示「运行中」，
# LAN 流量却已经不再被导入隧道（表现为全屋断网/直连）。只有真缺规则才重启，
# 否则每次 NAT 重载都白抖一次全屋网络。
rules_installed() {
    lan_if=$(get_cfg lan_if); [ -n "$lan_if" ] || lan_if="br0"
    table=$(get_cfg table);   [ -n "$table" ] || table="200"
    tun_name=$(get_cfg tun_name); [ -n "$tun_name" ] || tun_name="phantom0"
    dns_hijack=$(get_cfg dns_hijack); [ -n "$dns_hijack" ] || dns_hijack="1"

    # 内核分流靠这一条带掩码的规则（`fwmark 0x1/0x1 lookup 200`）。**只判"规则在不在"
    # 是不够的**：无掩码的旧形态满足"在"，语义上却只剩首个 SYN 进隧道（真机上表现为
    # 「TCP 连得上、TLS 卡死」）。所以这里连形态一起判，不匹配就让 nat 钩子换新规则。
    rule_line=$(ip rule show 2>/dev/null | grep -E "lookup[[:space:]]+${table}([[:space:]]|$)" | head -n 1)
    [ -n "$rule_line" ] || return 1
    case "$rule_line" in
        *fwmark*/*) : ;;
        *fwmark*) return 1 ;;   # 无掩码：语义已坏，按"规则不在位"处理
        *) : ;;                 # 兼容模式的通配 iif 规则：不是本模式的规则，放过
    esac
    for iface in $lan_if; do
        iptables -S FORWARD 2>/dev/null | grep -q -- "-i ${iface} -o ${tun_name} " || return 1
        iptables -S FORWARD 2>/dev/null | grep -q -- "-i ${tun_name} -o ${iface} " || return 1
        if [ "$dns_hijack" = "1" ]; then
            iptables -t nat -S PREROUTING 2>/dev/null \
                | grep -q -- "-i ${iface} -p udp --dport 53 -j DNAT" || return 1
        fi
    done
    return 0
}

start_nat() {
    # 走到这里一定是 nat-start 触发的（init.d/N98 软链或 /jffs 钩子），
    # 显式标上触发源，免得日志里看起来像用户手工重启。
    TRIGGER="nat"
    if [ "$(get_cfg enable)" != "1" ]; then
        return 0
    fi
    if is_running && rules_installed; then
        log_act "nat-start：转发规则健在，无需重启"
        return 0
    fi
    log_act "nat-start：转发规则被冲掉（或进程已退出），重启补回"
    restart
}

# ---------------------------------------------------------------- 定时任务

register_cron() {
    [ -f "${SCRIPTS_DIR}/${module}_cron.sh" ] || return 0
    "$SH" "${SCRIPTS_DIR}/${module}_cron.sh" sync >/dev/null 2>&1
    return 0
}

# ---------------------------------------------------------------- 状态

status() {
    if is_running; then
        echo "phantom: running (pid $(cat "$PIDFILE" 2>/dev/null))"
        echo "trigger: $(get_cfg run_trigger)"
        echo "enable: $(get_cfg enable)"
        lan_if=$(get_cfg lan_if); [ -n "$lan_if" ] || lan_if="br0"
        table=$(get_cfg table);   [ -n "$table" ] || table="200"
        echo "--- ip rule ---"
        ip rule show 2>/dev/null | grep -E "lookup (main|${table})"
        echo "--- table ${table} ---"
        ip route show table "$table" 2>/dev/null
        echo "--- health ---"
        if is_healthy; then
            echo "healthy（metrics 可读）"
        else
            echo "STALE（进程在但 metrics 无响应 → 僵死，LAN 流量会被黑洞吞掉）"
        fi
        echo "--- metrics ---"
        fetch_metrics 2>/dev/null | grep '^phantom' || echo "(metrics 不可用)"
    else
        echo "phantom: not running"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------- action

apply() {
    # 本函数由软件中心的 POST 同步调用 —— 必须尽快返回，且不往 stdout 写东西
    PHANTOM_QUIET=1
    # 页面上点的开关/提交一律算 user，detach_run 出来的子进程靠这个环境变量认。
    export PHANTOM_TRIGGER=user
    enable=$(get_cfg enable)
    if [ "$enable" = "1" ]; then
        set_cfg last_act "$(last_act_now 正在启动…)"
        # **已经跑着的时候必须重启，不能只 start。**
        # start 在「进程在跑且 metrics 健康」时会直接早退，于是 client.toml /
        # proxy_domains.txt 都不会重写 —— 用户改了配置、点了提交、页面显示成功，
        # 但隧道用的还是旧配置（"改了不生效"就是这么来的）。
        # 提交的语义是「保存并应用」，所以这里选 restart：先按旧配置干净回滚，
        # 再用新配置起来。仍然是后台派发，页面毫秒级返回。
        if is_running; then
            log_act "配置已保存，后台重启隧道以生效…"
            detach_run restart
        else
            log_act "配置已保存，后台启动隧道…"
            detach_run start
        fi
    else
        # 关闭是「用户等得起」的操作，但仍然只写日志、不回显
        stop
        set_cfg last_act "$(last_act_now 已保存并关闭)"
    fi
    trim_log
    return 0
}

# 一键网络体检：由 POST 同步调用，必须尽快返回 —— 真正干活的是
# phantom_health.sh（它要 ping 三个解析器 + 打两次 SOCKS5 请求，十几秒起步），
# 所以和测速一样后台派发。
run_health_complete() {
    PHANTOM_QUIET=1
    if [ ! -f "${SCRIPTS_DIR}/${module}_health.sh" ]; then
        log_line "错误：缺少 phantom_health.sh"
        return 1
    fi
    log_act "开始网络体检（结果在「运维」页，也可读 /_temp/phantom_health.txt）"
    detach_run _health_check
    return 0
}

# 后台真正执行体检（由 detach_run 调用）
run_health_now() {
    PHANTOM_QUIET=1
    "$SH" "${SCRIPTS_DIR}/${module}_health.sh" >>"$LOG" 2>&1
    return 0
}

# 页面「一键修复」：期望是关、但实际还有残留（进程/ip rule/iptables/cron）时用。
# 插件已经被关掉的前提下，这里不会有任何「顺手把隧道开起来」的副作用。
cleanup_residue() {
    PHANTOM_QUIET=1
    export PHANTOM_TRIGGER=user
    if [ "$(get_cfg enable)" = "1" ]; then
        log_act "cleanup：插件处于开启状态，仅重建定时任务"
    else
        stop
        log_act "cleanup：已清理残留进程与规则"
    fi
    register_cron
    trim_log
    return 0
}

clear_log() {
    : >"$LOG" 2>/dev/null
    log_line "日志已清空"
    return 0
}

run_speedtest() {
    # 同样由 POST 同步调用：只做检查 + 派发，真正的下载放到后台
    # （5MB 样本在 3Mbps 链路上要十几秒，留在前台等于让页面等十几秒）
    PHANTOM_QUIET=1
    if [ ! -f "${SCRIPTS_DIR}/${module}_speedtest.sh" ]; then
        log_line "错误：缺少 phantom_speedtest.sh"
        return 1
    fi
    if ! is_running; then
        log_line "错误：隧道未运行，请先启动再测速"
        set_cfg last_act "测速失败：隧道未运行"
        return 1
    fi
    set_cfg speed_last "测速中… $(date '+%m-%d %H:%M:%S')"
    log_line "开始测速（经 SOCKS5 127.0.0.1:1080，测 phantom 转发吞吐上限）…"
    detach_run _speedtest
    return 0
}

# 后台实际执行测速
run_speedtest_now() {
    PHANTOM_QUIET=1
    "$SH" "${SCRIPTS_DIR}/${module}_speedtest.sh" >>"$LOG" 2>&1
    trim_log
    return 0
}

do_diag() {
    if [ -f "${SCRIPTS_DIR}/${module}_diag.sh" ]; then
        "$SH" "${SCRIPTS_DIR}/${module}_diag.sh"
    else
        echo "缺少 phantom_diag.sh"
    fi
}

# ---------------------------------------------------------------- 调用约定
#
# 两套调用方式都要认 —— 这里踩过一次「点提交卡死」，改之前先读完这段。
#
#   1) 直接调用（SSH / init.d / cron / watchdog）
#        /bin/sh phantom_config.sh <action> [arg]
#      init.d 的 S98phantom.sh 是软链，开机由 ks-wan-start.sh 以 `start` 调用；
#      `ks <0|1>` 是历史入口，真实固件上并不会被用到。
#
#   2) 软件中心 POST（页面点「提交」/「测速」/「清空日志」）
#        POST /_api/ {"id":N,"method":"phantom_config.sh","params":[1],"fields":{…}}
#      httpdb 先把 fields 写进 dbus，再执行
#        /koolshare/scripts/phantom_config.sh <id> 1
#      —— **$1 是请求 id，action 在 $2**。对照 ks_app_install.sh 的 `case $2 in`
#      与 clash_downyamlsel.sh 的 `case $2 in`；clash_getbasicyaml.sh 在 params
#      为空时仍然 `http_response $1`，可见 id 永远是第一个参数。
#
# 判据：$1 本身是已知 action 就当直接调用；否则只要 $2 是已知 action 就按
# 软件中心调用解析；再不然，只要 $1 是纯数字（请求 id 的形态）也按软件中心
# 调用处理——认不出 action 时同样先回包再报错，页面不会卡住。
KNOWN_ACTIONS="1 2 3 start_nat start start_force stop restart status ks cron diag cleanup health _speedtest _health _health_check _trim"

is_known_action() {
    for _a in $KNOWN_ACTIONS; do
        [ "$1" = "$_a" ] && return 0
    done
    return 1
}

API_ID=""
ACTION="$1"
ARG2="$2"
if is_known_action "$1"; then
    : # 直接调用
elif [ -n "${2:-}" ] && is_known_action "$2"; then
    API_ID="$1"
    ACTION="$2"
    ARG2="${3:-}"
elif printf '%s' "$1" | grep -qE '^[0-9]{1,12}$'; then
    # 软件中心的请求 id 一定是纯数字。哪怕 action 认不出来，也必须回包 ——
    # 不回包页面就会一直等到 httpdb 超时，用户看到的是「卡住 + 后台执行失败」。
    API_ID="$1"
    ACTION="$2"
    ARG2="${3:-}"
fi

# 软件中心的响应体只认 JSON，脚本的 stdout 一律不往管道里写
[ -n "$API_ID" ] && PHANTOM_QUIET=1

# 回包必须在任何耗时动作之前，否则页面会一直等到 httpdb 超时
api_ack

case "$ACTION" in
    1|start|start_force|stop|restart|cleanup|start_nat|ks)
        acquire_lifecycle_lock || exit 1
        ;;
esac

case "$ACTION" in
    1)        apply ;;
    2)        clear_log ;;
    3)        run_speedtest ;;
    # 内部入口：由 detach_run 在后台调用，不要直接执行
    _speedtest) run_speedtest_now ;;
    # 内部入口：后台体检（health 的派发目标）
    _health_check) run_health_now ;;
    # 内部入口：给看门狗用，判断进程是「真活着」还是「僵死」（只能输出一个词）
    _health)
        if is_healthy; then echo healthy; else echo unhealthy; fi
        exit 0
        ;;
    # 内部入口：给看门狗用，只做日志裁剪。
    # 状态采样/看门狗都会写日志，而 trim_log 原本只在用户点提交时跑 —— 实测
    # 夜里能涨到 28k 行（约 3 MB），tmpfs 与页面轮询都被它拖累。
    _trim)
        PHANTOM_QUIET=1
        trim_log
        exit 0
        ;;
    start)    start ;;
    start_force)
        # 唯一能无视总开关启动的入口：安装脚本与 SSH 排障用，
        # 日志里会留下 [${TRIGGER}] 标记，事后能看出是谁绕过了开关。
        FORCE_START=1
        start
        ;;
    stop)     stop ;;
    restart)  restart ;;
    status)   status ;;
    start_nat) start_nat ;;
    cleanup)  cleanup_residue ;;
    health)   run_health_complete ;;
    cron)     register_cron ;;
    diag)     do_diag ;;
    ks)
        # 兼容入口（真实开机路径见上文：S98phantom.sh start）
        if [ "$ARG2" = "1" ]; then
            if [ "$(get_cfg enable)" = "1" ]; then
                start
            else
                stop
            fi
        else
            stop
        fi
        ;;
    *)
        log_line "错误：未知动作 '${ACTION}'（软件中心调用：id=${API_ID:-无}）"
        [ "${PHANTOM_QUIET:-0}" = "1" ] \
            || echo "Usage: $0 {1|2|3|start|start_force|stop|restart|status|start_nat|cleanup|cron|diag|ks <0|1>}"
        exit 1
        ;;
esac

trim_log
exit 0
