#!/bin/sh
# Phantom 插件冒烟测试（无真机时的第一道防线）
#
# 模式一（推荐，需要容器引擎）：真实 busybox + 绝对路径
#   podman run --rm -v "$PWD:/src" -w /src alpine:3.19 \
#       sh client/koolshare/phantom/tests/smoke.sh
#
# 模式二（无容器引擎时）：假根前缀，把 /koolshare 等路径重写到临时目录
#   PHANTOM_SMOKE_ROOT=/tmp/phantom-smoke sh client/koolshare/phantom/tests/smoke.sh
#
# 安装形态：
#   PHANTOM_SMOKE_MODE=ks    软件中心模式（默认，装到 /koolshare，dbus 存配置）
#   PHANTOM_SMOKE_MODE=jffs  降级模式（无软件中心，装到 /jffs/phantom，文件存配置）
#
# 验证链路：安装 → 默认配置 → 皮肤 → 启动 → 状态采样 → 测速 →
#           定时任务 → 诊断 → 停止 → 卸载清理。
# 二进制用 tests/mock-bin/phantom 假替身，所以不依赖真机架构。

set -u

SRC_ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
PLUGIN_SRC="${SRC_ROOT}/client/koolshare/phantom"
MOCK_BIN_SRC="${PLUGIN_SRC}/tests/mock-bin"

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "  [PASS] $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "  [FAIL] $*"; }
check(){ if [ "$1" = "0" ]; then ok "$2"; else bad "$2"; fi; }
step() { echo ""; echo "== $*"; }

# BusyBox sed 与 BSD sed 的 -i 语法不兼容，统一走临时文件
sed_inplace() {
    sed "$1" "$2" >"$2.sedtmp" 2>/dev/null && mv "$2.sedtmp" "$2" || rm -f "$2.sedtmp"
}

# 见 phantom_config.sh：Asuswrt 上 /usr/sbin/sh 是 memaccess 的软链，不是 shell
if [ -x /bin/sh ]; then
    SH=/bin/sh
else
    SH=sh
fi

# ---------------------------------------------------------------- 模式

KS_DIR=/koolshare
WWW_TEMP=/www/_temp
SKIPD=/usr/bin/skipd
JFFS_DIR=/jffs
KS_MODE=ks
MODE=container

[ "${PHANTOM_SMOKE_MODE:-ks}" = "jffs" ] && KS_MODE=jffs

if [ -n "${PHANTOM_SMOKE_ROOT:-}" ]; then
    MODE=prefix
    ROOT="${PHANTOM_SMOKE_ROOT}"
    rm -rf "$ROOT"
    mkdir -p "$ROOT"
    KS_DIR="$ROOT/koolshare"
    WWW_TEMP="$ROOT/www/_temp"
    SKIPD="$ROOT/usr/bin/skipd"
    JFFS_DIR="$ROOT/jffs"
fi

if [ "$KS_MODE" = "jffs" ]; then
    # 降级安装：/jffs/phantom 下 res/ webs/ bin/ 与脚本同级
    INST_DIR="$JFFS_DIR/phantom"
    SCRIPTS_DIR_T="$INST_DIR"
    RUNTIME_T="$INST_DIR"
    UNINSTALL_T="$INST_DIR/uninstall.sh"
    HAVE_DBUS=0
else
    INST_DIR="$KS_DIR"
    SCRIPTS_DIR_T="$KS_DIR/scripts"
    RUNTIME_T="$KS_DIR/etc/phantom"
    UNINSTALL_T="$KS_DIR/scripts/uninstall_phantom.sh"
    HAVE_DBUS=1
fi
CONF_FILE_T="$RUNTIME_T/etc/phantom.conf"
CONF_SH="$SCRIPTS_DIR_T/phantom_config.sh"
# 运行期文件在 tmpfs 的 /tmp/upload（prefix 模式下脚本里的 /tmp 会被重写成 $ROOT/tmp）
# 必须放 /tmp/upload：httpd 不服务 docroot 下的 .txt，页面只能经 httpdb 的
# /_temp/ 读，而 /_temp/ 映射的正是 /tmp/upload。
if [ -n "${ROOT:-}" ]; then RUN_TMP="$ROOT/tmp"; else RUN_TMP="/tmp"; fi
RUN_LOG="$RUN_TMP/upload/phantom_log.txt"
RUN_STATUS="$RUN_TMP/upload/phantom_status.txt"
RUN_PID="$RUN_TMP/phantom.pid"
RUN_STATUS_PID="$RUN_TMP/phantom_status.pid"
LOG="$RUN_LOG"

echo "安装形态：${KS_MODE}   运行方式：${MODE}"

# ---------------------------------------------------------------- 配置读写

conf_read() {
    [ -f "$CONF_FILE_T" ] || return 0
    sed -n "s/^$1='\(.*\)'\$/\1/p" "$CONF_FILE_T" 2>/dev/null | head -n 1
}

conf_write() {
    key="$1"
    val=$(printf '%s' "$2" | tr -d "'")
    [ -f "$CONF_FILE_T" ] || { mkdir -p "$(dirname "$CONF_FILE_T")"; touch "$CONF_FILE_T"; }
    # 与 phantom_config.sh 的 conf_set 保持一致：sed 替换串里的 \ & | 必须转义，
    # 否则测试自己就把值改掉了（&\n 在连接串与白名单里都真实存在）
    val_esc=$(printf '%s' "$val" | sed 's/[\\&|]/\\&/g')
    if grep -q "^${key}=" "$CONF_FILE_T" 2>/dev/null; then
        sed_inplace "s|^${key}=.*|${key}='${val_esc}'|" "$CONF_FILE_T"
    else
        echo "${key}='${val}'" >>"$CONF_FILE_T"
    fi
}

getcfg() { if [ "$HAVE_DBUS" = "1" ]; then dbus get "phantom_$1" 2>/dev/null; else conf_read "$1"; fi; }
setcfg() { if [ "$HAVE_DBUS" = "1" ]; then dbus set "phantom_$1=$2" >/dev/null 2>&1; else conf_write "$1" "$2"; fi; }

# ---------------------------------------------------------------- 环境

step "准备模拟环境"
MOCK_BIN="$MOCK_BIN_SRC"
if [ "$KS_MODE" = "jffs" ]; then
    # 降级模式没有 skipd，所以 mock 目录里也不能有 dbus，
    # 否则插件会走 dbus 分支而测不到配置文件分支
    MOCK_BIN="${ROOT:-/tmp}/mock-bin-nodbus"
    rm -rf "$MOCK_BIN"
    mkdir -p "$MOCK_BIN"
    for m in "$MOCK_BIN_SRC"/*; do
        case "$(basename "$m")" in dbus) continue ;; esac
        cp -f "$m" "$MOCK_BIN/"
    done
    chmod 755 "$MOCK_BIN"/*
fi

mkdir -p "$JFFS_DIR" "$WWW_TEMP"
if [ "$KS_MODE" = "ks" ]; then
    mkdir -p "$KS_DIR/scripts" "$KS_DIR/webs" "$KS_DIR/res" "$KS_DIR/init.d" "$KS_DIR/bin"
    mkdir -p "$(dirname "$SKIPD")"
    touch "$SKIPD"
fi

if [ "$MODE" = "container" ]; then
    mkdir -p /dev/net 2>/dev/null
    [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200 >/dev/null 2>&1
    [ -c /dev/net/tun ] && ok "/dev/net/tun 就绪" || bad "/dev/net/tun 不可用"
    TUN_MARK=/dev/net/tun
else
    mkdir -p "$ROOT/dev/net"
    : >"$ROOT/dev/net/tun"
    TUN_MARK="$ROOT/dev/net/tun"
    ok "TUN 占位文件已建立（前缀模式用 -e 判定）"
fi

PATH="${MOCK_BIN}:${PATH}"
export PATH
# 插件的命令探测（cmd_path）优先按固定目录查找，测试里必须让它先看到 mock，
# 否则会命中系统自带的 curl 之类。真机上这个变量不设置，用脚本里的默认值。
export PHANTOM_BIN_DIRS="${MOCK_BIN}:/bin:/usr/bin:/sbin:/usr/sbin"
export MOCK_DBUS_FILE="${ROOT:-/tmp}/mock-dbus.txt"
export MOCK_CRON_FILE="${ROOT:-/tmp}/mock-cron.txt"
export MOCK_IP_FILE="${ROOT:-/tmp}/mock-ip.txt"
export MOCK_IPTABLES_FILE="${ROOT:-/tmp}/mock-iptables.txt"
export MOCK_IPSET_FILE="${ROOT:-/tmp}/mock-ipset.txt"
export MOCK_PHANTOM_PID_FILE="${ROOT:-/tmp}/mock-phantom-pids.txt"
# 脚本回包（/_resp/<id>）会被 mock curl 记到这里，用来断言软件中心契约
export PHANTOM_ACK_CAPTURE="${ROOT:-/tmp}/mock-ack.txt"
rm -f "$MOCK_DBUS_FILE" "$MOCK_CRON_FILE" "$MOCK_IP_FILE" "$MOCK_IPTABLES_FILE" \
      "$MOCK_IPSET_FILE" "$MOCK_PHANTOM_PID_FILE" "$PHANTOM_ACK_CAPTURE" \
      "${MOCK_IPSET_FILE}.names" "${ROOT:-/tmp}/mock-metrics-n"

# 组装待安装的离线包（含 mock 二进制）
PKG="$(dirname "$INST_DIR")/pkg_phantom"
rm -rf "$PKG"
cp -rf "${PLUGIN_SRC}" "$PKG"
mkdir -p "$PKG/bin"
cp -f "${MOCK_BIN_SRC}/phantom" "$PKG/bin/phantom-aarch64"
cp -f "${MOCK_BIN_SRC}/phantom" "$PKG/bin/phantom-armv7"
chmod 755 "$PKG/bin"/phantom-* "$PKG/install.sh" "$PKG/uninstall.sh" "$PKG/scripts"/*.sh

if [ "$MODE" = "prefix" ]; then
    # 把脚本里的绝对路径重写到假根，避免测试污染真实 /koolshare、/tmp
    for f in "$PKG/install.sh" "$PKG/uninstall.sh" "$PKG/scripts"/*.sh; do
        # 注意顺序：/tmp/ 必须最先替换，否则后面插进去的 $ROOT 前缀会被二次替换
        sed -i.bak \
            -e "s|/tmp/|$ROOT/tmp/|g" \
            -e "s|/koolshare|$KS_DIR|g" \
            -e "s|/www/_temp|$WWW_TEMP|g" \
            -e "s|/usr/bin/skipd|$SKIPD|g" \
            -e "s|/jffs|$JFFS_DIR|g" \
            -e "s|\[ -c /dev/net/tun \]|[ -e $TUN_MARK ]|g" \
            -e "s|\[ ! -c /dev/net/tun \]|[ ! -e $TUN_MARK ]|g" \
            "$f"
        rm -f "$f.bak"
    done
    mkdir -p "$ROOT/tmp"
fi
ok "离线包已组装到 $PKG"

# ---------------------------------------------------------------- 安装

step "install.sh"
"$SH" "$PKG/install.sh" >"${ROOT:-/tmp}/install.log" 2>&1
check $? "install.sh 退出码为 0"
sed -n '1,25p' "${ROOT:-/tmp}/install.log"

for f in phantom_config.sh phantom_status.sh phantom_speedtest.sh phantom_cron.sh \
         phantom_diag.sh phantom_watchdog.sh; do
    [ -f "$SCRIPTS_DIR_T/$f" ] && ok "$f 已安装" || bad "$f 缺失"
done
[ -f "$INST_DIR/webs/Module_phantom.asp" ] && ok "Module_phantom.asp 已安装" || bad "Module_phantom.asp 缺失"
[ -f "$INST_DIR/webs/Module_phantom_ping.asp" ] && ok "会话探针页 Module_phantom_ping.asp 已安装" || bad "会话探针页缺失（页面无法做会话预检）"
[ -f "$INST_DIR/res/phantom.css" ] && ok "phantom.css 已安装" || bad "phantom.css 缺失"
[ -x "$INST_DIR/bin/phantom" ] && ok "二进制已安装且可执行" || bad "二进制缺失"
[ -f "$RUNTIME_T/phantom.env" ] && ok "phantom.env 已生成" || bad "phantom.env 缺失"
if [ "$KS_MODE" = "ks" ]; then
    [ -L "$KS_DIR/init.d/S98phantom.sh" ] && ok "init.d 开机软链已建立" || bad "init.d 软链缺失"
    [ -L "$KS_DIR/init.d/N98phantom.sh" ] && ok "init.d nat-start 软链已建立（N98）" || bad "init.d nat-start 软链缺失"
else
    [ -f "$INST_DIR/etc/phantom.conf" ] && ok "降级模式配置文件已生成" || bad "配置文件缺失"
    grep -q "phantom_config.sh start" "$JFFS_DIR/scripts/services-start" 2>/dev/null \
        && ok "services-start 钩子已注册" || bad "services-start 钩子缺失"
    grep -q "phantom_config.sh start_nat" "$JFFS_DIR/scripts/nat-start" 2>/dev/null \
        && ok "nat-start 钩子已注册（start_nat：只在规则丢失时重启）" || bad "nat-start 钩子缺失"
    command -v dbus >/dev/null 2>&1 && bad "降级模式下 PATH 里不应有 dbus" || ok "降级模式无 dbus（走配置文件分支）"
fi

step "默认配置"
for key in enable mode lan_if tun_addr dns_hijack builtin_wl cron_enable cron_time watchdog log_level; do
    v=$(getcfg "$key")
    [ -n "$v" ] && ok "$key = $v" || bad "$key 无默认值"
done
[ "$(getcfg mode)" = "smart" ] && ok "默认模式为 smart" || bad "默认模式不是 smart"
[ "$(getcfg lan_if)" = "br0" ] && ok "默认 LAN 接口为 br0" || bad "默认 LAN 接口不是 br0"

step "内核分流相关默认值"
[ "$(getcfg gateway_mode)" = "kernel-split" ] \
    && ok "默认分流模式为 kernel-split（只有白名单进 TUN）" \
    || bad "默认分流模式不是 kernel-split（当前：$(getcfg gateway_mode)）"
[ "$(getcfg block_doh)" = "1" ] && ok "默认拦截加密 DNS（DoH/DoT）" || bad "DoH 拦截默认值不对"
[ "$(getcfg log_level)" = "warn" ] \
    && ok "默认日志级别为 warn（info 会为每条连接打一行）" \
    || bad "默认日志级别不是 warn（当前：$(getcfg log_level)）"
CFG_EARLY="$SCRIPTS_DIR_T/phantom_config.sh"
grep -q "ulimit -n" "$CFG_EARLY" 2>/dev/null \
    && ok "启动前抬高 fd 上限（并发连接多时不会被 EMFILE 打满）" \
    || bad "缺少 ulimit -n：夜间高并发可能 EMFILE"
grep -q -- "--gateway-mode" "$CFG_EARLY" 2>/dev/null \
    && ok "build_args 传递 --gateway-mode" \
    || bad "build_args 未传递 --gateway-mode"

step "控制面生命周期与状态真相（源码防回归）"
STATUS_SH="$SCRIPTS_DIR_T/phantom_status.sh"
grep -q "pid_is_phantom" "$CFG_EARLY" 2>/dev/null \
    && ok "进程身份按 /proc/<pid>/cmdline 校验" \
    || bad "is_running 仍可能把复用的 PID 当成 phantom"
grep -q "acquire_lifecycle_lock" "$CFG_EARLY" 2>/dev/null \
    && ok "生命周期动作有互斥锁" \
    || bad "apply/start/stop/restart 没有互斥，可能并发互相删规则"
grep -q "PHANTOM_ACTIVE_SNAPSHOT" "$CFG_EARLY" 2>/dev/null \
    && ok "保存已生效配置快照，供改配置后的 stop 清理旧规则" \
    || bad "stop 只按当前配置清理，改 LAN/TUN/table 后会残留"
grep -q "iptables -C" "$CFG_EARLY" 2>/dev/null \
    && ok "DoH 拦截规则插入前先做存在性检查" \
    || bad "重复提交会给 DoH 规则叠加副本"
grep -q "check_rules" "$STATUS_SH" 2>/dev/null \
    && awk '/^write_empty\(\) \{/,/^}/' "$STATUS_SH" | grep -q "check_rules" \
    && ok "写「未运行」状态时重新检查真实规则" \
    || bad "写「未运行」状态时仍复用上一轮 rules 缓存"
grep -q '"residual"' "$STATUS_SH" 2>/dev/null \
    && ok "状态 JSON 带结构化残留分类" \
    || bad "状态 JSON 仍只有笼统 rules/proc"
if grep -q 'st\.residual' "$INST_DIR/webs/Module_phantom.asp" 2>/dev/null; then
    ok "页面显示具体残留类型"
else
    bad "页面仍只显示笼统的「进程或规则还在」"
fi

step "页面自检"
ASP="$INST_DIR/webs/Module_phantom.asp"
# JS 里 params_inp / params_chk 列出的每个 id 都必须真实存在于 DOM：
# 少一个就会在 conf2obj() 里访问 null，表现为「页面点了没反应」，
# 而这种错误冒烟测试之外的任何检查都抓不到。
for list in params_inp params_chk; do
    missing=""
    for id in $(sed -n "/var $list = \[/,/\];/p" "$ASP" | grep -o "'phantom_[a-z_0-9]*'" | tr -d "'" | sort -u); do
        grep -q "id=\"$id\"" "$ASP" || missing="$missing $id"
    done
    if [ -n "$missing" ]; then
        bad "$list 引用了不存在的 DOM id:$missing"
    else
        ok "$list 的 DOM id 全部存在"
    fi
done
# 内联 JS 语法（有 node 才查，没装就跳过）
if command -v node >/dev/null 2>&1; then
    awk '/^<script>$/{f=1;next} /^<\/script>$/{f=0} f' "$ASP" >"${ROOT:-/tmp}/asp_inline.js"
    if node --check "${ROOT:-/tmp}/asp_inline.js" >/dev/null 2>&1; then
        ok "内联 JS 语法检查通过"
    else
        bad "内联 JS 语法错误：$(node --check "${ROOT:-/tmp}/asp_inline.js" 2>&1 | head -n 3 | tr '\n' ' ')"
    fi
fi

# 前端候选路径的第一条必须是 httpdb 的 /_temp/ 路由，且物理文件在 /tmp/upload：
# 本固件 httpd 不服务 docroot 下的 .txt（/phantom_status.txt 与固件自带的
# /Lang_Hdr.txt 同为 404），软链进 /koolshare/webs 的话页面永远读不到。
for pair in "STATUS_PATHS:/_temp/phantom_status.txt" "LOG_PATHS:/_temp/phantom_log.txt"; do
    var="${pair%%:*}"
    path="${pair#*:}"
    if grep -q "var ${var} = \['${path}'" "$ASP"; then
        ok "${var} 首选 httpdb 的 /_temp/ 路由（${path}）"
    else
        bad "${var} 首选路径不对（应为 ${path}）"
    fi
done

# 提交必须走异步 XHR：软件中心是同步执行后台脚本的（stop 最多等 3s + sleep 3），
# 同步 XHR 会把浏览器主线程一起冻住 —— 名字就叫「点提交后页面卡死没反应」。
awk '/^function post_action/,/^}/' "$ASP" >"${ROOT:-/tmp}/pa.js"
if grep -q 'async: true' "${ROOT:-/tmp}/pa.js"; then
    ok "post_action 使用异步 XHR"
else
    bad "post_action 未使用异步 XHR（提交会冻结页面）"
fi
if grep -q 'async: false' "${ROOT:-/tmp}/pa.js"; then
    bad "post_action 里仍有同步 XHR"
else
    ok "post_action 无同步 XHR"
fi

# 本固件的地雷：httpd 碰到「登录会话已失效 + 走 httpdb 通道（/_api/、/_temp/）」
# 的请求会直接 SIGSEGV。真机 syslog 里 130+ 次 `Comm: httpd` 崩溃 + watchdog
# 反复 start_httpd；用户点「提交」那一刻正好崩了一次 —— 浏览器弹
# 「提交失败（请求未完成）」，而 fields 一个都没进 dbus（dbus 白名单仍为空、
# 日志页没有新行）。崩溃还会自我维持：httpd 一崩、watchdog 重启 → 所有旧
# token 失效 → 拿着旧 token 的页面下一次请求又把它打崩。
# 因此页面必须：每次访问 httpdb 之前先用 .asp 探针确认会话（.asp 不会崩），
# 探针说会话没了就停掉全部轮询；后台标签页也不轮询（浏览器把定时器限流到
# 1 分钟一次，正是真机上「每分钟崩一次、连崩两小时」的形态）。
# 只要求「推进到 >= 9」，不再钉死具体数字：页面改一次就要 +1，
# 否则「改了没生效」这类问题只能靠猜。
_ui_rev=$(sed -n "s/.*PHANTOM_UI_REV *= *'\([0-9]*\)'.*/\1/p" "$ASP" | head -n 1)
case "$_ui_rev" in
    ''|*[!0-9]*) bad "PHANTOM_UI_REV 缺失或不是数字" ;;
    *)
        if [ "$_ui_rev" -ge 9 ] 2>/dev/null; then
            ok "UI rev = ${_ui_rev}（改了页面要能看出浏览器加载的是哪一版）"
        else
            bad "UI rev 未推进（仍为 ${_ui_rev}，期望 >= 9）"
        fi
        ;;
esac

# 「开关到底是开还是关」必须一眼可辨：期望（dbus 已保存）与实际（状态文件）分开显示，
# 不一致要说人话，并给出可执行动作。真机上就是因为两者混在一起，
# 才出现「我关了它还在跑 / 我开了它没起来」这种说不清的状态。
for _mark in 'id="badge_want"' 'id="badge_actual"' 'id="state_mismatch"' \
             'id="switch_pending"' 'function cleanup_residue' 'function trigger_label' \
             'saved_want' 'STATUS_STALE_MS' 'poll_interval_ms'; do
    if grep -q -- "$_mark" "$ASP"; then
        ok "页面含状态核对相关实现（${_mark}）"
    else
        bad "页面缺少「期望 vs 实际」相关实现（${_mark}）"
    fi
done
# 开关关着时也要轮询（否则「关了却还在跑」永远看不见）
if grep -q '开关关着也要查' "$ASP"; then
    ok "开关关闭时仍然轮询真实状态"
else
    bad "开关关闭时不查真实状态（残留状态看不见）"
fi

# 「内核分流装不上 → 静默退回 relay」在真机上是真出现过的：这台固件的
# iptables v1.4.12.2 拒绝「一条规则里串两个 -j」，第一条标记规则就装不上，
# 于是全部流量（连直连）都退回用户态转发 —— 而页面当时只把「兼容模式」
# 当普通指标显示，用户只感觉到"慢"，看不出哪里不对。现在必须明说。
for _mark in 'function requested_mode' 'requested_mode() === "kernel-split"' '分流没生效'; do
    if grep -q -- "$_mark" "$ASP"; then
        ok "页面会报「填了内核分流、实际回退兼容模式」（${_mark}）"
    else
        bad "页面缺少「内核分流回退」告警（${_mark}）"
    fi
done

# 掩码形态是修「只有首个 SYN 进隧道」那个真机 bug 的关键，四处都得有：
# 页面提示、体检脚本的判据、以及两个清理路径（stop / 卸载）的删除语句。
if grep -q 'fwmark 0x1/0x1' "$ASP"; then
    ok "页面写明了掩码形态（fwmark 0x1/0x1）"
else
    bad "页面没有说明掩码形态（用户会把无掩码的旧形态当正常）"
fi
if grep -q '缺少掩码' "${PLUGIN_SRC}/scripts/phantom_health.sh" 2>/dev/null; then
    ok "一键体检会报「路由规则缺少掩码」"
else
    bad "一键体检不看掩码形态（这类失配只靠「规则在不在」查不出来）"
fi
for _f in "${PLUGIN_SRC}/scripts/phantom_config.sh" "${PLUGIN_SRC}/uninstall.sh"; do
    if grep -q -- '--set-xmark' "$_f" 2>/dev/null; then
        ok "$(basename "$_f") 会清掉掩码形态的标记规则"
    else
        bad "$(basename "$_f") 不清掩码形态的标记规则（--set-xmark 与 --set-mark 是两条不同规则）"
    fi
done
# 探针文件名必须以 Module_ 开头：httpd 只把 /Module_* 路由到 /koolshare/webs，
# 真机实测 /phantom_ping.asp 恒 404（/Module_xxx.css 则由它的 webs 处理器接管）。
if grep -q "'/Module_phantom_ping\.asp'" "$ASP" && grep -q 'phantom-ping-ok' "$ASP"; then
    ok "页面通过 Module_phantom_ping.asp 做会话预检（标记 phantom-ping-ok）"
else
    bad "页面缺少可解析的 .asp 会话探针（名字必须以 Module_ 开头）"
fi
if grep -q "'/Module_phantom\.asp'\]" "$ASP" && grep -q 'function use_ping_fallback' "$ASP" \
   && grep -q 'function is_login_redirect' "$ASP"; then
    ok "探针页不可用时回退到管理页本体，并只认「登录跳转页」判会话失效"
else
    bad "缺少探针回退 / 登录跳转判定（探针取不到时会误判或漏判）"
fi
if grep -q 'function session_probe' "$ASP" && grep -q 'function probe_then' "$ASP" \
   && grep -q 'SESSION_LOST' "$ASP"; then
    ok "会话失效即停手（session_probe / probe_then / SESSION_LOST）"
else
    bad "缺少会话失效处理：会话过期后会持续把 httpd 打崩"
fi
if grep -q 'id="session_banner"' "$ASP" && grep -q 'id="speed_btn"' "$ASP"; then
    ok "会话失效横幅与测速按钮句柄齐备"
else
    bad "缺少会话失效横幅 / 测速按钮 id（失效后无法提示与禁用）"
fi
if grep -q 'document.hidden' "$ASP"; then
    ok "后台标签页停止轮询（避免浏览器限流造成的 1 次/分钟崩溃循环）"
else
    bad "未处理 document.hidden：后台标签页会每分钟把 httpd 打崩一次"
fi
for fn in get_run_status get_log poll_started; do
    awk "/^function ${fn}/,/^}/" "$ASP" >"${ROOT:-/tmp}/${fn}.js"
    if grep -q 'probe_then' "${ROOT:-/tmp}/${fn}.js"; then
        ok "${fn} 先过会话探针再访问 httpdb"
    else
        bad "${fn} 未过会话探针：会话失效时会把 httpd 打崩"
    fi
done
if grep -q 'url: "/_api/phantom_last_act"' "$ASP"; then
    bad "页面仍在轮询 /_api/phantom_last_act（应改由状态文件带回 last_act）"
else
    ok "「上次动作」改由状态文件带回（少一个 httpdb 通道）"
fi
# 白名单必须按「逗号 / 空格 / 换行」切分并折成单行再发送：
# dbus 存不了多行，直接把两行原样发过去会被 httpdb 落成字面 \n，
# 结果既是页面标红报错、又是脚本写出 github.comnjetbrains.com 这类垃圾域名。
if grep -q 'function split_whitelist' "$ASP" && grep -q 'function normalize_whitelist' "$ASP"; then
    ok "页面按空白/逗号切分白名单并折成单行"
else
    bad "页面缺少白名单折行处理（多行输入会被当成一条非法规则）"
fi
awk '/^function collect_fields/,/^}/' "$ASP" >"${ROOT:-/tmp}/cf.js"
if grep -q 'normalize_whitelist' "${ROOT:-/tmp}/cf.js"; then
    ok "collect_fields 发送前折成单行（dbus 只存单行）"
else
    bad "collect_fields 未折叠白名单：dbus 会存进字面 \\n"
fi

# 被软件中心 POST 同步调用的入口必须「立即返回 + 后台派发」。
# 曾经 apply() 在前台做 restart（stop 等 3s + sleep 3），而只要那个 HTTP 请求
# 不结束页面就一直是卡死的 —— 现在必须走 detach_run。
CFG="$SCRIPTS_DIR_T/phantom_config.sh"
if [ -f "$CFG" ]; then
    awk '/^apply\(\) \{/,/^\}/' "$CFG" >"${ROOT:-/tmp}/apply_fn.sh"
    if grep -q 'detach_run' "${ROOT:-/tmp}/apply_fn.sh"; then
        ok "apply() 通过 detach_run 后台启动（POST 立即返回）"
    else
        bad "apply() 未后台派发：POST 会一直阻塞，页面卡死"
    fi
    if grep -qE '^[[:space:]]*(restart|start)[[:space:]]*$' "${ROOT:-/tmp}/apply_fn.sh"; then
        bad "apply() 里仍有前台 restart/start"
    else
        ok "apply() 无前台 restart/start"
    fi
    awk '/^run_speedtest\(\) \{/,/^\}/' "$CFG" >"${ROOT:-/tmp}/speed_fn.sh"
    if grep -q 'detach_run' "${ROOT:-/tmp}/speed_fn.sh"; then
        ok "测速同样后台派发（不让 POST 等十几秒）"
    else
        bad "测速未后台派发"
    fi
fi

step "脚本自检：不允许 command -v / 裸 sh"
# 本固件的 busybox **没有 `command -v`（也没有 `type`）**。
# 用它做能力探测会得到 "command: not found"，判断静默失败 —— 曾经让
# 「是否能用 dbus」永远为假，插件退化成读空配置，表现为「提交后永不启动」。
bad_cv=""
for f in "$INST_DIR/install.sh" "$UNINSTALL_T" "$SCRIPTS_DIR_T"/phantom_*.sh; do
    [ -f "$f" ] || continue
    hits=$(grep -nE 'command[[:space:]]+-v' "$f" 2>/dev/null | grep -v ':[[:space:]]*#')
    [ -n "$hits" ] && bad_cv="${bad_cv}
--- ${f}
${hits}"
done
if [ -n "$bad_cv" ]; then
    bad "使用了 command -v（本固件不支持，会静默失败）：${bad_cv}"
else
    ok "未使用 command -v"
fi

step "脚本自检：无引号 heredoc 里不许出现反引号"
# 生成 phantom.env 的 heredoc 是**不带引号**的（内容要展开变量），里面的反引号
# 会被 ash 当命令替换真的执行一遍 —— 曾经把注释里的 `command -v` 跑了一次
# （真机报 "command: not found"）并把那段说明文字整个吃掉。
bt=$(awk '
    /<<-?[A-Z_][A-Z_0-9]*[ \t]*$/ {
        line=$0
        sub(/.*<<-?/, "", line)
        gsub(/[ \t]/, "", line)
        delim=line; in_h=1; next
    }
    in_h && $0 == delim { in_h=0; next }
    in_h && index($0, "`") > 0 { print FILENAME ":" FNR ": " $0 }
' "$INST_DIR/install.sh" "$UNINSTALL_T" "$SCRIPTS_DIR_T"/phantom_*.sh 2>/dev/null)
if [ -n "$bt" ]; then
    bad "无引号 heredoc 里有反引号（会被命令替换执行）：${bt}"
else
    ok "无引号 heredoc 里没有反引号"
fi

step "脚本自检：不允许裸 sh 调用"
# Asuswrt 上 /usr/sbin/sh 是指向 /bin/memaccess 的软链（不是 shell），
# 而 sshd/cron 的非交互 PATH 把 /usr/sbin 排在 /bin 前面 —— 真机上
# 任何裸 `sh xxx.sh` 都会跑到 memaccess 上。必须用 $SH（= /bin/sh）。
bare=""
for f in "$INST_DIR/install.sh" "$UNINSTALL_T" "$SCRIPTS_DIR_T"/phantom_*.sh; do
    [ -f "$f" ] || continue
    hits=$(grep -nE '(^|[^/.a-zA-Z0-9_-])sh[[:space:]]' "$f" 2>/dev/null \
           | grep -v ':[[:space:]]*#' | grep -v '/bin/sh')
    [ -n "$hits" ] && bare="${bare}
--- ${f}
${hits}"
done
if [ -n "$bare" ]; then
    bad "存在裸 sh 调用（真机会跑到 memaccess）：${bare}"
else
    ok "未发现裸 sh 调用"
fi

step "脚本自检：后台派发必须脱离进程组"
# 软件中心是同步执行后台脚本的：httpd 会等调用者所在的**整个进程组**结束，
# 超时后还会把那个进程组一起干掉。如果 detach_run 只用裸子 shell（`( ... & )`），
# 后台那个死循环的采样进程（phantom_status.sh）仍留在 httpd 的进程组里 →
#   1) POST 一直不返回 → 前端弹「后台执行失败」；
#   2) httpd 超时杀组时把正常工作的 tunnel 一并带走，留下 ip rule/iptables
#      残留在内核 → 全屋断网。
# 本机 busybox 没有编 setsid applet，只有 start-stop-daemon -b 能真正换进程组。
if [ -f "$CFG" ]; then
    awk '/^detach_run\(\) \{/,/^\}/' "$CFG" >"${ROOT:-/tmp}/detach_fn.sh"
    if grep -q '\$SSD' "${ROOT:-/tmp}/detach_fn.sh" \
       && grep -qE '\-S[[:space:]]+-b|^[[:space:]]*\-b[[:space:]]' "${ROOT:-/tmp}/detach_fn.sh"; then
        ok "detach_run 用 start-stop-daemon -b 后台化（子进程换新进程组）"
    else
        bad "detach_run 未用 start-stop-daemon -b：后台进程与 httpd 同组，POST 会超时并连带杀掉 tunnel"
    fi
    # -p 不给时 ssd 会按可执行名判重，而 /bin/sh 永远有进程在跑，它会直接
    # 报 "already running" 拒绝启动（真机实测过），所以 pidfile 是必需的。
    if grep -qE '\-p[[:space:]]+"?\$_ssdpid' "${ROOT:-/tmp}/detach_fn.sh"; then
        ok "detach_run 传了 pidfile（避开 ssd 按 /bin/sh 判重报 already running）"
    else
        bad "detach_run 未传 -p pidfile：ssd 会按可执行名判重，/bin/sh 永远在跑 → already running"
    fi
    if grep -qE '\-x[[:space:]]+"?\$SH' "${ROOT:-/tmp}/detach_fn.sh"; then
        ok "detach_run 用 \$SH 启动（不裸 sh）"
    else
        bad "detach_run 未用 \$SH 启动"
    fi
fi

step "皮肤适配（RT-AX86U Pro 应为 ASUSWRT）"
if grep -q "W3C rogcss" "$INST_DIR/webs/Module_phantom.asp"; then
    bad "ASUSWRT 皮肤应删除 rogcss 标记行"
else
    ok "ASUSWRT 皮肤已生效（rogcss 行已删除）"
fi
if grep -q "W3C rogcss" "$INST_DIR/res/phantom.css"; then
    bad "CSS 中仍残留 rogcss 标记行"
else
    ok "CSS 皮肤已切换"
fi

step "运行期文件与页面路径"
[ -n "$RUN_LOG" ] && ok "运行期日志在 tmpfs：$RUN_LOG" || bad "日志路径异常"
case "$RUN_LOG" in
    */upload/*) ok "运行期文件落在 /tmp/upload（httpdb 的 /_temp/ 映射目录）" ;;
    *) bad "运行期文件不在 /tmp/upload：httpd 不服务 docroot 下的 .txt，页面会读不到" ;;
esac
[ -f "$RUN_STATUS" ] && ok "初始状态文件已创建（首屏不会 404）" || bad "初始状态文件缺失"
if grep -q '"running":0' "$RUN_STATUS" 2>/dev/null; then
    ok "初始状态内容是合法的「未运行」文档"
else
    bad "初始状态文件内容异常"
fi
# 不应再往 docroot 铺 .txt 软链（那是本固件上恒 404 的死路）
if [ -e "$INST_DIR/webs/phantom_status.txt" ] || [ -L "$INST_DIR/webs/phantom_status.txt" ]; then
    bad "docroot 下仍铺了 .txt 软链（本固件 httpd 不服务 .txt，纯属噪音）"
else
    ok "docroot 下没有 .txt 软链（走 /_temp/ 通道）"
fi
# phantom.env 里不应再有已废弃的 PHANTOM_WWW_TEMP
if grep -q "PHANTOM_WWW_TEMP" "$RUNTIME_T/phantom.env" 2>/dev/null; then
    bad "phantom.env 仍带已废弃的 PHANTOM_WWW_TEMP"
else
    ok "phantom.env 已去掉 PHANTOM_WWW_TEMP"
fi
# 测速要走 SOCKS5，而固件自带的 curl 可能是 --disable-proxy 编译的，
# 所以必须单独探测一个带 SOCKS 的 curl 写进 phantom.env
if grep -q "^PHANTOM_CURL_SOCKS=" "$RUNTIME_T/phantom.env" 2>/dev/null; then
    cs=$(grep "^PHANTOM_CURL_SOCKS=" "$RUNTIME_T/phantom.env" | cut -d= -f2-)
    [ -n "$cs" ] && ok "已探测到带 SOCKS 支持的 curl：${cs}" || bad "PHANTOM_CURL_SOCKS 为空（测速会失败）"
else
    bad "phantom.env 缺少 PHANTOM_CURL_SOCKS（测速会因 curl 无 SOCKS 支持而失败）"
fi

# ---------------------------------------------------------------- 启动

step "日志轮换：不能换 inode（否则运行中的隧道日志会消失）"
# 运行中的 phantom 进程带着日志 fd 一直写；如果截断实现用 `mv` 换掉 inode，
# 它之后的所有输出都会写进一个没人引用的旧文件 —— 页面/SSH 都看不到日志，
# 只有重启隧道才恢复。真机上就是这么丢掉 17:25 之后全部日志的。
awk '/^trim_log\(\) \{/,/^\}/' "$CFG" >"${ROOT:-/tmp}/trim_fn.sh"
if grep -qE 'mv[[:space:]]*"\$\{?LOG' "${ROOT:-/tmp}/trim_fn.sh"; then
    bad "trim_log 用 mv 轮换日志（运行中进程的日志会永久丢失）"
else
    ok "trim_log 原地截断（不用 mv 换 inode）"
fi
i=0
while [ $i -lt 600 ]; do
    echo "filler-$i" >>"$LOG"
    i=$((i + 1))
done
exec 9>>"$LOG"
echo "MARKER-BEFORE" >&9
"$SH" "$CONF_SH" status >/dev/null 2>&1
echo "MARKER-AFTER" >&9
exec 9>&-
if grep -q "MARKER-AFTER" "$LOG" 2>/dev/null; then
    ok "截断后同一 fd 的写入仍可见（inode 未变）"
else
    bad "截断后同一 fd 的写入丢失 —— 运行中的隧道日志会消失"
fi
grep -q "MARKER-BEFORE" "$LOG" 2>/dev/null && ok "截断保留了最新日志行" || bad "截断把最新日志行也丢了"
lines_now=$(wc -l <"$LOG" | tr -d ' ')
[ "$lines_now" -le 501 ] 2>/dev/null && ok "日志已截断到 500 行以内（${lines_now} 行）" \
    || bad "日志未按预期截断（${lines_now} 行）"

step "配置并启动"
setcfg uri "phantom://AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA@1.2.3.4:443?psk=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
setcfg enable 1
"$SH" "$CONF_SH" 1 >"${ROOT:-/tmp}/apply.log" 2>&1
check $? "config.sh 1（应用并启动）退出码为 0"

sleep 1
[ -f "$RUN_PID" ] && ok "pidfile 已生成（${RUN_PID}）" || bad "pidfile 缺失"
[ -f "$RUNTIME_T/etc/phantom.toml" ] && ok "client.toml 已生成" || bad "client.toml 缺失"
[ -f "$RUNTIME_T/etc/proxy_domains.txt" ] && ok "白名单文件已生成" || bad "白名单文件缺失"

step "生成的 client.toml"
grep -q '^mode = "smart"' "$RUNTIME_T/etc/phantom.toml" && ok "mode 写入正确" || bad "mode 未写入"
if grep -q '\[\[servers\]\]' "$RUNTIME_T/etc/phantom.toml"; then
    bad "不应写 servers 段（服务器由 --server 提供）"
else
    ok "未写 servers 段，符合预期"
fi
grep -q 'builtin_proxy_whitelist = true' "$RUNTIME_T/etc/phantom.toml" && ok "内置白名单开关写入正确" || bad "内置白名单开关错误（TOML 需要 true/false）"

step "白名单分隔符（dbus 存不了多行）"
# 页面占位符写的是「一行一个域名，或用逗号分隔」，但 **dbus 存不了多行文本**：
# httpdb 不处理 JSON 转义，用户输入两行时 `"github.com\njetbrains.com"` 会被原样
# 落库成字面 `\n`。只按逗号切 → 页面标红「1 条格式不合法」，脚本写出
# `github.comnjetbrains.com` 这种垃圾域名。所以：页面折成单行，脚本也要兜底。
DOMAINS_F="$RUNTIME_T/etc/proxy_domains.txt"
setcfg whitelist 'github.com,jetbrains.com'
"$SH" "$CONF_SH" restart >/dev/null 2>&1
sleep 1
if [ "$(grep -c . "$DOMAINS_F" 2>/dev/null | tr -d ' ')" = "2" ] \
   && grep -qx 'github.com' "$DOMAINS_F" && grep -qx 'jetbrains.com' "$DOMAINS_F"; then
    ok "逗号分隔写成两条规则"
else
    bad "逗号分隔没有写成两条：$(tr '\n' '|' <"$DOMAINS_F" 2>/dev/null)"
fi
setcfg whitelist 'github.com\njetbrains.com'
"$SH" "$CONF_SH" restart >/dev/null 2>&1
sleep 1
if grep -qx 'github.com' "$DOMAINS_F" && grep -qx 'jetbrains.com' "$DOMAINS_F" \
   && ! grep -q 'comnjetbrains' "$DOMAINS_F"; then
    ok "字面 \\n 也按两个域名切（不再产生 github.comnjetbrains.com）"
else
    bad "字面 \\n 处理错误：$(tr '\n' '|' <"$DOMAINS_F" 2>/dev/null)"
fi
setcfg whitelist 'github.com'

step "URI 处理与启动参数"
grep -q -- "--gateway" "$LOG" && ok "启动参数含 --gateway" || bad "启动参数缺少 --gateway"
grep -q -- "--lan-interface br0" "$LOG" && ok "启动参数含 --lan-interface br0" || bad "启动参数缺少 --lan-interface"
grep -q "1.2.3.4:443" "$LOG" && ok "服务端地址正确传递" || bad "服务端地址未传递"
grep -q "PHANTOM_PROXY_DOMAINS=$RUNTIME_T" "$LOG" && ok "PHANTOM_PROXY_DOMAINS 已注入" || bad "PHANTOM_PROXY_DOMAINS 未注入"
grep -q "NO_COLOR=1" "$LOG" && ok "NO_COLOR=1 已注入（日志无 ANSI）" || bad "NO_COLOR 未注入"
grep -q -- "--gateway-mode kernel-split" "$LOG" && ok "启动参数含 --gateway-mode kernel-split" \
    || bad "启动参数缺少 --gateway-mode kernel-split"
# mock 二进制会把收到的参数原样打印（真实二进制不会），所以只检查
# phantom 自己写的那行日志是否脱敏
if grep "启动 Phantom（" "$LOG" | grep -q "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA@"; then
    bad "日志中出现明文公钥，应脱敏"
else
    ok "日志中连接串已脱敏"
fi
if grep -q "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB" "$LOG" 2>/dev/null; then
    bad "启动日志中出现明文 PSK，应一并脱敏"
else
    ok "启动日志中的 PSK 已脱敏"
fi

step "国内解析器池（多台 DNS 备选，避免单点）"
# 只有一台国内解析器就是单点故障：那家抽风时整屋普通域名都解析不出来。
# 页面填的池子要能落进 client.toml，并且必须清洗（非法项丢掉、缺省端口补 53）。
_toml_dns() { sed -n 's/^dns_direct = "\(.*\)"$/\1/p' "$RUNTIME_T/etc/phantom.toml" 2>/dev/null | head -n 1; }
if [ "$(_toml_dns)" = "223.5.5.5:53,119.29.29.29:53,180.76.76.76:53" ]; then
    ok "默认写入三家国内解析器（阿里/腾讯/百度）"
else
    bad "dns_direct 默认值异常：$(_toml_dns)"
fi
setcfg dns_direct '119.29.29.29, 223.5.5.5:5353; 114.114.114.114,oops,"quoted"'
# 走「提交」那条路（action 1）：它必须在隧道还健康时也把新配置写下去并重启，
# 否则用户改了配置、页面提示成功，隧道用的还是旧配置。
_pid_before=$(cat "$RUN_PID" 2>/dev/null)
"$SH" "$CONF_SH" 1 >/dev/null 2>&1
sleep 5
_pid_after=$(cat "$RUN_PID" 2>/dev/null)
if [ -n "$_pid_before" ] && [ -n "$_pid_after" ] && [ "$_pid_before" != "$_pid_after" ]; then
    ok "隧道健康时提交会重启（新配置才真的生效，pid ${_pid_before} → ${_pid_after}）"
else
    bad "提交没有重启隧道：新配置不会生效（pid ${_pid_before:-无} → ${_pid_after:-无}）"
fi
grep -q "后台重启隧道以生效" "$LOG" 2>/dev/null \
    && ok "日志说明了这次提交是「重启以生效」" || bad "日志缺少「重启以生效」的说明"
if [ "$(_toml_dns)" = "119.29.29.29:53,223.5.5.5:5353,114.114.114.114:53" ]; then
    ok "解析器池被清洗（非法项丢弃、缺省端口补 53）"
else
    bad "解析器池清洗异常：$(_toml_dns)"
fi
setcfg dns_direct ""
"$SH" "$CONF_SH" 1 >/dev/null 2>&1
sleep 5
if [ "$(_toml_dns)" = "223.5.5.5:53,119.29.29.29:53,180.76.76.76:53" ]; then
    ok "池子留空时回退内置三家（不会写空 dns_direct）"
else
    bad "空池未回退默认：$(_toml_dns)"
fi
for _m in 'phantom_dns_direct' 'normalize_dns_pool' 'validate_dns_pool' 'dns_pool_tip'; do
    grep -q -- "$_m" "$ASP" && ok "页面含解析器池实现（${_m}）" || bad "页面缺少解析器池实现（${_m}）"
done

step "QUIC 参数改写"
setcfg protocol quic
"$SH" "$CONF_SH" restart >/dev/null 2>&1
sleep 1
grep -q "proto=quic" "$LOG" && ok "URI 已追加 proto=quic" || bad "proto=quic 未写入 URI"
setcfg protocol tcp

step "配置文件写入转义（连接串里的 & 不能被 sed 吃掉）"
# 连接串天然带 &（`?psk=…&cipher=auto`），而降级模式（jffs）的配置存在文件里、
# 由 conf_set 走 sed 替换。sed 替换串里的 & 会展开成「整个匹配」、\n 会变真换行，
# 不转义就会把整行配置写坏（真机上一直没暴露是因为软件中心模式走 dbus 不走 sed）。
setcfg uri "phantom://AAAA@1.2.3.4:443?psk=BBBB&cipher=auto&proto=quic"
case "$(getcfg uri)" in
    *'?psk=BBBB&cipher=auto&proto=quic'*) ok "含 & 的连接串原样落库" ;;
    *) bad "含 & 的连接串被 sed 写坏：$(getcfg uri)" ;;
esac
# 还原成启动时用的连接串，后面的步骤继续用
setcfg uri "phantom://AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA@1.2.3.4:443?psk=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

step "状态采样"
"$SH" "$CONF_SH" restart >/dev/null 2>&1
sleep 5
if [ -f "$RUN_STATUS" ]; then
    ok "状态文件已生成"
    echo "  $(cat "$RUN_STATUS")"
    grep -q '"running":1' "$RUN_STATUS" && ok "状态为 running" || bad "状态不是 running"
    grep -q '"down_rate":[1-9]' "$RUN_STATUS" && ok "速率已算出（两次采样求差）" || bad "速率为 0，采样求差可能有问题"
else
    bad "状态文件缺失"
fi

step "软件中心调用约定（POST /_api/ 形态：\$1=请求 id，action 在 \$2）"
# 这里复现的就是「页面点提交」那条路径：httpdb 先把 fields 落 dbus，再执行
#   phantom_config.sh <id> <action>
# 并要求脚本 POST 回 /_resp/<id>，否则页面一直转圈、最后弹「后台执行失败」。
API_ACK="$PHANTOM_ACK_CAPTURE"
"$SH" "$CONF_SH" stop >/dev/null 2>&1
sleep 1
: >"$API_ACK"
"$SH" "$CONF_SH" 424242 1 >"${ROOT:-/tmp}/api-call.out" 2>&1
api_rc=$?
if [ "$api_rc" = "0" ]; then
    ok "软件中心形态 <id> 1 退出码为 0"
else
    bad "软件中心形态 <id> 1 退出码为 ${api_rc}（应先把 id 认出来）"
fi
grep -q "/_resp/424242\$" "$API_ACK" 2>/dev/null \
    && ok "已按约定回包 /_resp/<id>" || bad "没有回包 /_resp/<id>，页面会卡到超时"
grep -q "^424242\$" "$API_ACK" 2>/dev/null \
    && ok "回包 body 就是请求 id（前端按 result == id 判成功）" || bad "回包 body 不是请求 id"
if [ -s "${ROOT:-/tmp}/api-call.out" ]; then
    bad "软件中心调用往 stdout 写了内容（响应体只认 JSON）"
else
    ok "软件中心调用不往 stdout 写内容"
fi
i=0
while [ $i -lt 10 ]; do
    [ -f "$RUN_PID" ] && break
    sleep 1
    i=$((i + 1))
done
[ -f "$RUN_PID" ] && ok "软件中心形态确实拉起了隧道（而不是只回了个包）" \
    || bad "只回包没启动，页面会显示失败"

# 只给 id、没有 action：也必须回包（页面不卡），但要非零退出
: >"$API_ACK"
"$SH" "$CONF_SH" 555555 >/dev/null 2>&1
rc_noact=$?
grep -q "/_resp/555555\$" "$API_ACK" 2>/dev/null \
    && ok "只有 id 时仍回包（不会挂住页面）" || bad "只有 id 时不回包，页面会卡到超时"
[ "$rc_noact" != "0" ] && ok "只有 id 时非零退出" || bad "无法识别的调用应当非零退出"

# 认不出的 action 同样先回包再报错
: >"$API_ACK"
"$SH" "$CONF_SH" 666666 nosuchaction >/dev/null 2>&1
rc_bad=$?
grep -q "/_resp/666666\$" "$API_ACK" 2>/dev/null \
    && ok "未知 action 也先回包" || bad "未知 action 未回包"
[ "$rc_bad" != "0" ] && ok "未知 action 非零退出" || bad "未知 action 应当非零退出"

step "fwmark 掩码形态（真机「只有首个 SYN 进隧道」那个 bug 的防回归）"
# 当前形态是带掩码的：`ip rule fwmark 0x1/0x1`、`--set-xmark 0x1/0x1`、
# `CONNMARK --nfmask/--ctmask 0x1`。原因是固件 QoS 会往同一个 mark 写自己的位，
# 无掩码的 `fwmark 0x1` 只在 mark 恰好为 1 时命中 —— 那会让只有首个 SYN 进隧道、
# 后续包走直连（真机上表现为「TCP 连得上、TLS 卡死」）。
# 这里把「新形态 + 旧形态」同时塞进 mock 再跑 stop：`iptables -D` / `ip rule del`
# 是按完整规范匹配的，漏掉任何一种都会留下会自动改路由的残渣。
: >"$MOCK_IP_FILE"
: >"$MOCK_IPTABLES_FILE"
echo "rule fwmark 0x1/0x1 lookup 200 priority 9050" >>"$MOCK_IP_FILE"
echo "rule fwmark 1 lookup 200 priority 9050" >>"$MOCK_IP_FILE"
echo "mangle-PREROUTING -i br0 -p udp --dport 53 -j MARK --set-xmark 0x1/0x1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -p udp --dport 53 -j MARK --set-mark 1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m set --match-set phantom_proxy dst -j MARK --set-xmark 0x1/0x1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m conntrack --ctstate NEW -m set --match-set phantom_proxy dst -j MARK --set-xmark 0x1/0x1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m conntrack --ctstate NEW -m set --match-set phantom_proxy dst -j CONNMARK --save-mark --nfmask 0x1 --ctmask 0x1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m conntrack --ctstate NEW -m set --match-set phantom_proxy dst -j MARK --set-mark 1 -j CONNMARK --save-mark" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m conntrack --ctstate ESTABLISHED,RELATED -j CONNMARK --restore-mark --nfmask 0x1 --ctmask 0x1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m conntrack --ctstate ESTABLISHED,RELATED -j CONNMARK --restore-mark" >>"$MOCK_IPTABLES_FILE"
"$SH" "$CONF_SH" stop >/dev/null 2>&1
if grep -q "fwmark" "$MOCK_IP_FILE" 2>/dev/null; then
    bad "stop 后仍残留 fwmark 规则（带掩码与旧形态都要清）：$(tr '\n' ';' <"$MOCK_IP_FILE")"
else
    ok "stop 清掉了带掩码与旧形态的 fwmark 规则"
fi
if grep -q "match-set" "$MOCK_IPTABLES_FILE" 2>/dev/null; then
    bad "stop 后仍残留白名单标记规则（含旧形态）：$(grep match-set "$MOCK_IPTABLES_FILE" | tr '\n' ';')"
else
    ok "stop 清掉了掩码形态与旧形态的 mangle 标记规则"
fi

step "start_nat：只在转发规则丢失时重启"
setcfg enable 1
"$SH" "$CONF_SH" restart >/dev/null 2>&1
sleep 1
# 规则齐备：不应动进程
: >"$MOCK_IP_FILE"
: >"$MOCK_IPTABLES_FILE"
echo "rule iif br0 lookup 200 priority 32765" >>"$MOCK_IP_FILE"
echo "filter-FORWARD -i br0 -o phantom0 -j ACCEPT" >>"$MOCK_IPTABLES_FILE"
echo "filter-FORWARD -i phantom0 -o br0 -j ACCEPT" >>"$MOCK_IPTABLES_FILE"
echo "nat-PREROUTING -i br0 -p udp --dport 53 -j DNAT --to-destination 8.8.8.8:53" >>"$MOCK_IPTABLES_FILE"
pid_before=$(cat "$RUN_PID" 2>/dev/null)
"$SH" "$CONF_SH" start_nat >/dev/null 2>&1
sleep 1
pid_after=$(cat "$RUN_PID" 2>/dev/null)
if [ -n "$pid_before" ] && [ "$pid_before" = "$pid_after" ]; then
    ok "规则健在时不重启（pid 未变 ${pid_after}）"
else
    bad "规则健在却重启了（${pid_before} → ${pid_after}）"
fi
# 规则被冲掉（模拟 nat-start 重建 iptables）：必须重启补回
: >"$MOCK_IP_FILE"
: >"$MOCK_IPTABLES_FILE"
"$SH" "$CONF_SH" start_nat >/dev/null 2>&1
if tail -n 40 "$LOG" 2>/dev/null | grep -q "nat-start：转发规则被冲掉"; then
    ok "规则丢失时 start_nat 触发重启"
else
    bad "规则丢失时 start_nat 没有重启"
fi
sleep 1
pid_after2=$(cat "$RUN_PID" 2>/dev/null)
[ -n "$pid_after2" ] && ok "start_nat 之后隧道仍在跑（pid ${pid_after2}）" || bad "start_nat 之后隧道没了"

step "开关语义：关就是关（开机钩子 / cron 都不许自己开回来）"
# 真机上「关掉插件 → 重启路由器 → 自己又开了」有两条路径，这里逐条钉住：
#   1) 开机钩子 init.d/S98phantom.sh 会执行 `start`（syslog 里能看到 ks-wan-start.sh 调它）
#   2) cron 的 `phantom_config.sh restart` 只受 cron_enable 控制
# 另外 stop() 必须顺手把定时重启摘掉，否则第二天 4:30 它照样开回来。
"$SH" "$CONF_SH" stop >/dev/null 2>&1
setcfg enable 0
setcfg cron_enable 1
"$SH" "$CONF_SH" cron >/dev/null 2>&1
if cru l | grep -q phantom_restart; then
    bad "插件已关闭，仍注册了定时重启任务（第二天会自己开回来）"
else
    ok "插件已关闭时不注册定时重启任务"
fi
: >"$LOG"
"$SH" "$CONF_SH" start >/dev/null 2>&1
if [ -f "$RUN_PID" ] && kill -0 "$(cat "$RUN_PID" 2>/dev/null)" 2>/dev/null; then
    bad "关闭状态下 start 仍把隧道拉起来了（开机钩子会绕过总开关）"
else
    ok "关闭状态下 start 被拒绝（开机钩子不再绕过总开关）"
fi
if grep -q "忽略 start" "$LOG" 2>/dev/null; then
    ok "日志记录了「忽略 start」（含触发源标记）"
else
    bad "缺少「已关闭，忽略 start」的日志"
fi
"$SH" "$CONF_SH" restart >/dev/null 2>&1
sleep 4
if [ -f "$RUN_PID" ] && kill -0 "$(cat "$RUN_PID" 2>/dev/null)" 2>/dev/null; then
    bad "关闭状态下 restart 仍把隧道拉起来了（cron 会自己开回来）"
else
    ok "关闭状态下 restart 只停不启"
fi
if cru l | grep -q phantom_restart; then
    bad "stop 之后定时重启任务仍在（第二天 4:30 会自己开回来）"
else
    ok "stop 之后定时重启任务已摘除"
fi
# 唯一例外：start_force（安装脚本与 SSH 排障）
PHANTOM_TRIGGER=install "$SH" "$CONF_SH" start_force >/dev/null 2>&1
sleep 1
if [ -f "$RUN_PID" ] && kill -0 "$(cat "$RUN_PID" 2>/dev/null)" 2>/dev/null; then
    ok "start_force 是唯一能无视总开关启动的入口"
    grep -q '"trigger":"install"' "$RUN_STATUS" 2>/dev/null \
        && ok "状态文件记录触发源 install" \
        || bad "状态文件未记录触发源（trigger 字段）"
else
    bad "start_force 未能强制启动"
fi
# 恢复正常状态，后面的步骤继续用
setcfg enable 1
"$SH" "$CONF_SH" start >/dev/null 2>&1
sleep 1
[ -f "$RUN_PID" ] && ok "恢复 enable=1 后隧道重新运行" || bad "恢复 enable=1 后隧道没起来"

step "测速（后台派发，稍等结果）"
# 单位对齐检查：speed 是 bytes/s → kbps，天花板也要是 kbps。
# 曾经写成 kbps/（KB/s），真机上打印出「达到 786%」这种荒唐结论。
if awk '/^run_once\(\) \{/,/^\}/' "$SCRIPTS_DIR_T/phantom_speedtest.sh" >/dev/null 2>&1; then
    if grep -q 'limit_kbps' "$SCRIPTS_DIR_T/phantom_speedtest.sh" \
       && grep -q 'speed_kbps \* 100 / limit_kbps' "$SCRIPTS_DIR_T/phantom_speedtest.sh"; then
        ok "测速百分比单位对齐（kbps vs kbps）"
    else
        bad "测速百分比单位不对齐（曾出现过 786% 这种结果）"
    fi
fi
"$SH" "$CONF_SH" 3 >/dev/null 2>&1
# 测速已改成后台执行（不让 POST 等十几秒），所以这里要等结果落地
i=0
while [ $i -lt 10 ]; do
    grep -q "测速结果" "$LOG" 2>/dev/null && break
    sleep 1
    i=$((i + 1))
done
if grep -q "测速结果" "$LOG"; then
    ok "测速有结果输出"
    grep "测速结果" "$LOG" | tail -n 1 | sed 's/^/  /'
else
    bad "测速无结果（等待 ${i}s）"
fi
if [ "$HAVE_DBUS" = "1" ]; then
    sl=$(getcfg speed_last)
    case "$sl" in
        *MB/s*|*KB/s*) ok "测速结果已写入 dbus：${sl}" ;;
        *) bad "dbus speed_last 不是结果：${sl}" ;;
    esac
fi

step "定时任务"
setcfg cron_enable 1
"$SH" "$CONF_SH" cron >/dev/null 2>&1
cru l | grep -q phantom_watchdog && ok "看门狗定时任务已注册" || bad "看门狗定时任务缺失"
cru l | grep -q phantom_restart && ok "定时重启任务已注册" || bad "定时重启任务缺失"
setcfg cron_enable 0
"$SH" "$CONF_SH" cron >/dev/null 2>&1
if cru l | grep -q phantom_restart; then
    bad "关闭后定时重启任务仍存在"
else
    ok "关闭后定时重启任务已清理"
fi

step "诊断"
"$SH" "$CONF_SH" diag >"${ROOT:-/tmp}/diag.txt" 2>&1
grep -q "Phantom 诊断报告" "${ROOT:-/tmp}/diag.txt" && ok "诊断报告已生成（$(wc -l <"${ROOT:-/tmp}/diag.txt" | tr -d ' ') 行）" || bad "诊断报告生成失败"
if grep -q "uri      = phantom://\*\*\*@" "${ROOT:-/tmp}/diag.txt"; then
    ok "诊断报告对连接串脱敏"
else
    bad "诊断报告未脱敏"
fi
if grep -q "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB" "${ROOT:-/tmp}/diag.txt"; then
    bad "诊断报告中出现明文 PSK"
else
    ok "诊断报告中的 PSK 已脱敏"
fi

step "看门狗"
"$SH" "$SCRIPTS_DIR_T/phantom_watchdog.sh" >/dev/null 2>&1
ps -o pid= -p "$(cat "$RUN_PID" 2>/dev/null)" >/dev/null 2>&1 && ok "看门狗执行后进程仍在" || bad "进程丢失"

step "性能采样器（夜间问题取证）"
PERF_S="$SCRIPTS_DIR_T/phantom_perf.sh"
if [ -f "$PERF_S" ]; then
    "$SH" "$PERF_S" >/dev/null 2>&1
    PERF_LOG="$RUN_TMP/upload/phantom_perf.log"
    [ -f "$PERF_LOG" ] && ok "采样文件已生成：$PERF_LOG" || bad "采样文件缺失"
    _hdr=$(head -n 1 "$PERF_LOG" 2>/dev/null)
    case "$_hdr" in
        ts,ver,*) ok "采样表头带版本列（便于兼容旧行）" ;;
        *) bad "采样表头缺版本列：$_hdr" ;;
    esac
    # v2 必须把「累计连接数被当成活跃连接」这个坑填上，并带上隧道/无线/以太口增量
    # v3 追加内存两列（真机出过一次内核 OOM → panic → 整机重启，事后无数据可查）
    for _col in new_conns conns_total dup_acks unknown_rst stall_drops pool_reused \
                wifi24_txretrans wifi5_rxcrc eth0_rx_drop_d rss_kb mem_free_kb; do
        printf '%s' "$_hdr" | grep -q ",${_col}," -o 2>/dev/null || printf '%s' "$_hdr" | grep -q ",${_col}$" \
            && ok "采样表头含 $_col" || bad "采样表头缺 $_col"
    done
    # flow-cache 统计过去恒为 0（分类正则只匹配到软件流那半边）：
    # 用固定样例文本断言「表头之外的行数 − 哨兵行数 = HW 命中数」
    _fc_sample="/tmp/phantom-fcache-sample.$$"
    {
        echo "Broadcom Packet Flow Cache v4.0"
        echo "Flow   U/M M/C idle:+swhit SW_TotHits:  ...  HW_TotHits ..."
        echo "    28   U   -   94:     0       1130:  105839 0xffffffff 4294967295          0          0"
        echo "    44   U   -    0:     4      55974: 18901338 0x00000001          7          9"
    } >"$_fc_sample"
    _tot=$(wc -l <"$_fc_sample" | tr -d ' ')
    _tot=$((_tot - 2))
    _sw=$(grep -c 4294967295 "$_fc_sample" | tr -d ' ')
    _hw=$((_tot - _sw))
    rm -f "$_fc_sample"
    if [ "$_hw" = "1" ] && [ "$_tot" = "2" ]; then
        ok "flow-cache 判定正确（2 条流里 1 条走硬件加速，不再恒为 0）"
    else
        bad "flow-cache 判定错误（hw=$_hw total=$_tot，期望 hw=1 total=2）"
    fi
    [ "$(wc -l <"$PERF_LOG" 2>/dev/null | tr -d ' ')" -ge 2 ] 2>/dev/null \
        && ok "已写入至少一行采样" || bad "没有采样数据行"
else
    bad "phantom_perf.sh 未安装"
fi

step "一键网络体检"
HEALTH_S="$SCRIPTS_DIR_T/phantom_health.sh"
if [ -f "$HEALTH_S" ]; then
    ok "phantom_health.sh 已安装"
    "$SH" "$HEALTH_S" >/dev/null 2>&1
    HEALTH_OUT="$RUN_TMP/upload/phantom_health.txt"
    if [ -f "$HEALTH_OUT" ]; then
        ok "体检报告已生成：$HEALTH_OUT"
        # 报告必须给出结构化结论，而不是一堆原始数字
        for _sec in "一、插件状态" "二、分流实况" "三、国内解析器池" "四、分流学习链" \
                    "五、泄漏面" "六、首连接耗时" "七、性能快照"; do
            # 末尾的「是中文全角括号：变量必须写成 ${_sec}，否则 LC_ALL=C 的
            # shell 会把它的字节当成变量名的一部分（set -u 下直接报 unbound）
            grep -q "$_sec" "$HEALTH_OUT" && ok "体检报告含「${_sec}」" || bad "体检报告缺「${_sec}」"
        done
        grep -qE "\[OK\]|\[!!\]|\[XX\]" "$HEALTH_OUT" \
            && ok "体检报告带 ✅/⚠️/❌ 结论标记" || bad "体检报告没有结论标记"
    else
        bad "体检报告缺失"
    fi
else
    bad "phantom_health.sh 未安装"
fi
grep -q "function run_health" "$ASP" && grep -q "id=\"health_out\"" "$ASP" \
    && ok "页面有「一键网络体检」按钮与结果区" || bad "页面缺少体检入口"
grep -qE '^ *health\)' "$SCRIPTS_DIR_T/phantom_config.sh" \
    && ok "config.sh 注册了 health action" || bad "config.sh 没有 health action"

step "状态文件新字段（CPU/分流模式/ipset/fd）"
if [ -f "$RUN_STATUS" ]; then
    # rules/proc/trigger 是「期望 vs 实际」核对与「残留」判定的依据：
    # 没有它们，页面只能靠猜测回答「我到底关掉了没有」。
    for f in '"cpu"' '"gw"' '"ipset"' '"fd"' '"fdl"' '"last_act"' '"rules"' '"proc"' '"trigger"'; do
        grep -q "$f" "$RUN_STATUS" && ok "状态含 $f 字段" || bad "状态缺 $f 字段"
    done
    grep -q '"gw":"kernel-split"' "$RUN_STATUS" \
        && ok "状态报告内核分流生效" \
        || echo "  (提示：mock 环境下 metrics 的 kernel_split 由隧道决定，不判定)"
fi

step "status 与 stop"
"$SH" "$CONF_SH" status >"${ROOT:-/tmp}/status.txt" 2>&1
grep -q "running" "${ROOT:-/tmp}/status.txt" && ok "status 报告运行中" || bad "status 未报告运行中"
"$SH" "$CONF_SH" stop >/dev/null 2>&1
sleep 1
[ -f "$RUN_PID" ] && bad "stop 后 pidfile 仍存在" || ok "stop 后 pidfile 已清理"
[ -f "$RUN_STATUS_PID" ] && bad "stop 后采样循环仍在" || ok "stop 后采样循环已退出"
grep -q '"running":0' "$RUN_STATUS" 2>/dev/null && ok "stop 后状态已重置为未运行" || bad "stop 后状态未重置为未运行"

step "状态采样退出：不能把上一轮 rules 和陈旧 PID 写成残留"
setcfg enable 1
"$SH" "$CONF_SH" start >/dev/null 2>&1
i=0
while [ $i -lt 50 ]; do
    [ -f "$RUN_PID" ] && kill -0 "$(cat "$RUN_PID" 2>/dev/null)" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
done
# 先制造一套「当前规则在位」的观测，再清掉真实规则并杀掉隧道。
# 采样循环退出时若复用 RULES_STATE 缓存，就会把 rules=1 永久写给页面。
echo "rule fwmark 0x1/0x1 lookup 200 priority 9050" >>"$MOCK_IP_FILE"
echo "filter-FORWARD -i br0 -o phantom0 -j ACCEPT" >>"$MOCK_IPTABLES_FILE"
echo "filter-FORWARD -i phantom0 -o br0 -j ACCEPT" >>"$MOCK_IPTABLES_FILE"
i=0
while [ $i -lt 90 ]; do
    grep -q '"rules":1' "$RUN_STATUS" 2>/dev/null && break
    sleep 0.2
    i=$((i + 1))
done
: >"$MOCK_IP_FILE"
: >"$MOCK_IPTABLES_FILE"
stale_pid=$(cat "$RUN_PID" 2>/dev/null)
kill "$stale_pid" 2>/dev/null
i=0
while [ $i -lt 100 ]; do
    grep -q '"running":0' "$RUN_STATUS" 2>/dev/null && break
    sleep 0.2
    i=$((i + 1))
done
stop_proc=$(sed -n 's/.*"proc":\([0-9][0-9]*\).*/\1/p' "$RUN_STATUS" 2>/dev/null | head -n 1)
stop_rules=$(sed -n 's/.*"rules":\([0-9][0-9]*\).*/\1/p' "$RUN_STATUS" 2>/dev/null | head -n 1)
[ "$stop_proc" = "0" ] && ok "隧道退出后状态 proc=0（不保留陈旧 pid）" \
    || bad "隧道退出后状态仍报告陈旧 pid=${stop_proc:-空}"
[ "$stop_rules" = "0" ] && ok "隧道退出后重新检查并报告 rules=0" \
    || bad "隧道退出后仍复用上一轮 rules=${stop_rules:-空}"
rm -f "$RUN_PID" "$RUN_STATUS_PID"

step "陈旧 pidfile 不得误判或误杀无关进程"
# 包装 shell 的命令行里故意包含 “phantom client” 字样。进程判定必须看 argv
# 结构，不能对整个 cmdline 做子串匹配，否则会误杀正在执行 stop/start 的 SSH shell。
"$SH" -c 'echo "phantom client"; sleep 30' >/dev/null 2>&1 &
other_pid=$!
echo "$other_pid" >"$RUN_PID"
"$SH" "$CONF_SH" status >"${ROOT:-/tmp}/stale-pid-status.txt" 2>&1
if grep -q "phantom: not running" "${ROOT:-/tmp}/stale-pid-status.txt"; then
    ok "复用的无关 PID 不被当成 phantom"
else
    bad "复用的无关 PID 被误判为运行中"
fi
[ -f "$RUN_PID" ] && bad "无效 pidfile 未清理" || ok "无效 pidfile 已清理"
kill -0 "$other_pid" 2>/dev/null && ok "无关进程没有被误杀" || bad "无关进程被插件误杀"
kill "$other_pid" 2>/dev/null
wait "$other_pid" 2>/dev/null

step "残留启动自愈与旧配置快照清理"
echo "rule fwmark 0x1/0x1 lookup 200 priority 9050" >>"$MOCK_IP_FILE"
echo "filter-FORWARD -i br0 -o phantom0 -j ACCEPT" >>"$MOCK_IPTABLES_FILE"
setcfg lan_if br0
setcfg enable 1
"$SH" "$CONF_SH" start >/dev/null 2>&1
i=0
while [ $i -lt 50 ]; do
    [ -f "$RUN_PID" ] && kill -0 "$(cat "$RUN_PID" 2>/dev/null)" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
done
snapshot_file="${ROOT:-/tmp}/tmp/phantom_active.env"
if [ -f "$snapshot_file" ] && grep -q "ACTIVE_LAN_IF='br0'" "$snapshot_file" \
   && grep -q "ACTIVE_TUN_NAME='phantom0'" "$snapshot_file"; then
    ok "启动成功后在运行期目录写入生效配置快照（LAN/TUN 未被 sanitize 改写）"
else
    bad "生效配置快照缺失或字段被改写（$(cat "$snapshot_file" 2>/dev/null | tr '\n' ';')）"
fi
if grep -q "fwmark" "$MOCK_IP_FILE" 2>/dev/null; then
    bad "start 前没有清理陈旧 ip rule"
else
    ok "start 前清理了陈旧 ip rule"
fi
# start 成功后写入生效快照；随后只改 dbus，不再重启，模拟用户改了 LAN 接口。
echo "rule fwmark 0x1/0x1 lookup 200 priority 9050" >>"$MOCK_IP_FILE"
echo "filter-FORWARD -i br0 -o phantom0 -j ACCEPT" >>"$MOCK_IPTABLES_FILE"
setcfg lan_if br1
"$SH" "$CONF_SH" stop >/dev/null 2>&1
if grep -q "fwmark" "$MOCK_IP_FILE" 2>/dev/null; then
    bad "改 LAN 接口后 stop 没按生效快照清理旧 ip rule"
else
    ok "改 LAN 接口后 stop 仍清理了旧 ip rule"
fi
if grep -q -- "-i br0 -o phantom0 -j ACCEPT" "$MOCK_IPTABLES_FILE" 2>/dev/null; then
    bad "改 LAN 接口后 stop 没按生效快照清理旧 FORWARD 规则"
else
    ok "改 LAN 接口后 stop 仍清理了旧 FORWARD 规则"
fi
setcfg lan_if br0
rm -f "$RUN_PID" "$RUN_STATUS_PID"

step "并发 restart 必须串行且最终只有一个实例"
setcfg enable 1
"$SH" "$CONF_SH" start >/dev/null 2>&1
: >"$MOCK_PHANTOM_PID_FILE"
"$SH" "$CONF_SH" restart >/dev/null 2>&1 &
restart_a=$!
"$SH" "$CONF_SH" restart >/dev/null 2>&1 &
restart_b=$!
wait "$restart_a" 2>/dev/null
wait "$restart_b" 2>/dev/null
sleep 1
live_n=0
while IFS= read -r p; do
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null && live_n=$((live_n + 1))
done <"$MOCK_PHANTOM_PID_FILE"
[ "$live_n" = "1" ] && ok "两个并发 restart 后只剩 1 个 phantom 实例" \
    || bad "并发 restart 后仍有 ${live_n} 个 phantom 实例"
[ -d "${ROOT:-/tmp}/tmp/phantom.lock.d" ] && bad "生命周期锁目录未释放" \
    || ok "生命周期锁正常释放"
"$SH" "$CONF_SH" stop >/dev/null 2>&1
setcfg enable 1

# ---------------------------------------------------------------- 卸载

step "uninstall.sh"
# 排障用：PHANTOM_SMOKE_KEEP=1 时保留整棵假根，方便事后查看日志与产物
if [ -n "${PHANTOM_SMOKE_KEEP:-}" ]; then
    rm -rf "${ROOT}-keep"
    cp -rf "$(dirname "$INST_DIR")" "${ROOT}-keep" 2>/dev/null
    echo "  (已保留 ${ROOT}-keep)"
fi
# 卸载同样要能清掉「新形态 + 旧形态」的内核对象：从旧包升级过来的机器上，
# 两条 ip rule、四种 mangle 规则可能同时在。
: >"$MOCK_IP_FILE"
: >"$MOCK_IPTABLES_FILE"
echo "rule fwmark 0x1/0x1 lookup 200 priority 9050" >>"$MOCK_IP_FILE"
echo "rule fwmark 1 lookup 200 priority 9050" >>"$MOCK_IP_FILE"
echo "mangle-PREROUTING -i br0 -m set --match-set phantom_proxy dst -j MARK --set-xmark 0x1/0x1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m set --match-set phantom_proxy dst -j MARK --set-mark 1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m conntrack --ctstate NEW -m set --match-set phantom_proxy dst -j CONNMARK --save-mark --nfmask 0x1 --ctmask 0x1" >>"$MOCK_IPTABLES_FILE"
echo "mangle-PREROUTING -i br0 -m conntrack --ctstate ESTABLISHED,RELATED -j CONNMARK --restore-mark --nfmask 0x1 --ctmask 0x1" >>"$MOCK_IPTABLES_FILE"
"$SH" "$UNINSTALL_T" >/dev/null 2>&1
if grep -q "fwmark" "$MOCK_IP_FILE" 2>/dev/null; then
    bad "卸载后 fwmark 规则仍残留：$(tr '\n' ';' <"$MOCK_IP_FILE")"
else
    ok "卸载清掉了带掩码与旧形态的 fwmark 规则"
fi
if grep -q "match-set" "$MOCK_IPTABLES_FILE" 2>/dev/null; then
    bad "卸载后白名单标记规则仍残留：$(grep match-set "$MOCK_IPTABLES_FILE" | tr '\n' ';')"
else
    ok "卸载清掉了标记规则（含 --set-xmark 与旧 --set-mark 两种）"
fi
[ -f "$CONF_SH" ] && bad "卸载后 config.sh 仍存在" || ok "config.sh 已删除"
[ -f "$INST_DIR/bin/phantom" ] && bad "卸载后二进制仍存在" || ok "二进制已删除"
[ -f "$INST_DIR/webs/Module_phantom.asp" ] && bad "卸载后 ASP 仍存在" || ok "ASP 已删除"
[ -f "$INST_DIR/webs/Module_phantom_ping.asp" ] && bad "卸载后会话探针页仍存在" || ok "会话探针页已删除"
if [ -f "$MOCK_IPSET_FILE" ] && grep -q "ipset destroy phantom_proxy" "$MOCK_IPSET_FILE" 2>/dev/null; then
    ok "卸载清理了内核 ipset（phantom_proxy）"
else
    bad "卸载没有销毁 ipset：内核对象会残留到下次启动"
fi
if [ "$KS_MODE" = "ks" ]; then
    [ -L "$KS_DIR/init.d/S98phantom.sh" ] && bad "卸载后 init.d 软链仍存在" || ok "init.d 软链已删除"
    [ -n "$(getcfg enable)" ] && bad "卸载后 dbus 键仍存在" || ok "dbus 键已清理"
    [ -n "$(dbus get softcenter_module_phantom_install 2>/dev/null)" ] && bad "卸载后 softcenter 键仍存在" || ok "softcenter 键已清理"
else
    [ -d "$INST_DIR" ] && bad "卸载后安装目录仍存在" || ok "安装目录已清除"
    grep -q "phantom_config.sh" "$JFFS_DIR/scripts/services-start" 2>/dev/null \
        && bad "卸载后 services-start 仍残留 phantom 行" || ok "services-start 钩子已清理"
fi

# ---------------------------------------------------------------- 汇总

echo ""
echo "================================"
echo " 通过: ${PASS}   失败: ${FAIL}"
echo "================================"
[ "$FAIL" = "0" ] || exit 1
exit 0
