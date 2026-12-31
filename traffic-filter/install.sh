#!/bin/sh
set -eu
umask 077
export PATH=/usr/sbin:/sbin:/usr/bin:/bin:/usr/local/bin
run_filter() {
    work=$(mktemp -d /tmp/traffic-filter.XXXXXXXX)
    trap 'rm -rf "$work"' EXIT
    cat > "$work/controller" <<'LOCAL_FILTER_END'
#!/bin/sh
# Standalone, local egress filter for an ordinary Linux node. No proxy migration.
set -eu
umask 077
export PATH=/usr/sbin:/sbin:/usr/bin:/bin:/usr/local/bin LC_ALL=C
new_version=tf-d3a8d114c26fc03f
usage() {
    cat <<'HELP'
用法  sh install.sh [check|--apply|status|metrics|rollback|version]
  check     只预检。默认动作，也可用 --dry-run
  --apply   新机按需补包安装，已知旧版原地升级，同版只验活
  status    核验本机已装版本，显示拦截计数
  metrics   只读输出本机状态与拦截指标（Prometheus 文本）
  rollback  关闭本脚本安装的过滤、自检和自启，保留停用标记
  version   显示当前安装包的规则版本
仅用于普通 Linux 落地机。本机直连出站共用规则，安装不重启代理。
HELP
}
[ "$#" -le 1 ] || { usage >&2; exit 64; }
action=${1:-check}
case "$action" in
    --help|-h|help) usage; exit 0 ;;
    version|--version) echo "$new_version"; exit 0 ;;
    --dry-run) action=check ;;
    --apply|install) action=install ;;
    check|status|metrics|rollback|auto|wait|watch|repair|prepare|rescue) ;;
    *) usage >&2; exit 64 ;;
esac
fail() {
    if [ "$action" = metrics ]; then exec 1>&2; fi
    printf 'step=%s\n' "$1"
    case "$1" in
        require_root) echo "请用 root 执行本机操作。" ;;
        disabled|not_enabled|inactive) echo "已停用或服务未运行。请先核对人工停用记录，不会自动启用。" ;;
        metrics_unsupported) echo "已装旧版不提供此接口。可用 status 核验，查询不会升级。" ;;
        different_installer|controller_changed) echo "安装程序版本未知或有改动，保留现场。请使用与本机匹配的原版程序。" ;;
        existing*|*_drift|*_changed|incomplete_install) echo "检测到已有安装、冲突或文件变化。请先核实归属，勿删除规则和安装记录。" ;;
        locked) echo "另一次操作尚未结束，请稍后重试。" ;;
        missing_*) echo "请检查依赖和本机软件源。仅在新装时用 --apply 自动补包。" ;;
        missing|no_local_install) echo "未找到独立安装。请先执行 sh install.sh check 检查本机。" ;;
        *) echo "请核对上述阶段的系统条件与安装记录，再用 sh install.sh status 核验。" ;;
    esac >&2
    exit 42
}
previous=/var/lib/latiao-maintenance/traffic-filter-precutover
old=latiao-outbound-guard
new=latiao-traffic-filter
legacy=latiao_outbound_guard
table=latiao_traffic_filter
timer=$new-disable
disabled=/etc/$new/disabled
base=/etc/$old
guard=/usr/local/lib/latiao/outbound-guard-firewall
runner=/usr/local/lib/$new
if [ -d /run/systemd/system ]; then
    manager=systemd
    unit=/etc/systemd/system/$old.service
    boot=/etc/systemd/system/$new.service
else
    manager=openrc
    unit=/etc/init.d/$old
    boot=/etc/init.d/$new
fi
sha() { sha256sum "$1" | cut -d' ' -f1; }
fingerprint() { sha256sum | cut -d' ' -f1; }
regular() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(readlink -f "$1")" = "$1" ] &&
        [ "$(stat -c %u:%h "$1")" = 0:1 ] || fail unsafe_file
    case $(stat -c %a "$1") in [4567][045][045]) ;; *) fail writable_file;; esac
}
private_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ "$(readlink -f "$1")" = "$1" ] &&
        [ "$(stat -c %u "$1")" = 0 ] || fail unsafe_directory
    case $(stat -c %a "$1") in 7[045][045]) ;; *) fail writable_directory;; esac
}
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
enabled() {
    if [ "$manager" = systemd ]; then systemctl is-enabled --quiet "$1" 2>/dev/null
    else [ -L /etc/runlevels/default/"$1" ]; fi
}
svc() {
    if [ "$manager" = systemd ]; then
        if [ "$1" = status ]; then systemctl is-active --quiet "$2"
        else timeout -k 5 60 systemctl "$1" "$2" 9>&- >/dev/null; fi
    else
        case $1 in
            enable) rc-update add "$2" default >/dev/null ;;
            disable) rc-update del "$2" default >/dev/null ;;
            *) timeout -k 5 50 rc-service "$2" "$1" 9>&- >/dev/null ;;
        esac
    fi
}
reload() { if [ "$manager" = systemd ]; then systemctl daemon-reload; fi; }
rule_snapshot() {
    nft -nst list ruleset > "$tmp/live"
    if grep -Eq '(^|[[:space:]])(notrack|redirect|tproxy|queue|vmap)([[:space:]]|$)|flow add|daddr set|latiao_traffic_filter_observe' "$tmp/live"; then fail bypass; fi
    # Docker's loopback-only published TCP ports cannot rewrite a public destination.
    # Require the local-only callers and an explicit loopback match on every translation.
    if ! awk '
        /^table / {nat=($2=="ip" && $3=="nat"); chain=""}
        $1=="chain" {chain=$2}
        nat && / (jump|goto) DOCKER([[:space:]]|$)/ {
            if (chain=="PREROUTING" && $0 ~ /^[[:space:]]*fib daddr type (local|2) counter jump DOCKER$/) pre++
            else if (chain=="OUTPUT" && $0 ~ /^[[:space:]]*ip daddr != 127[.]0[.]0[.]0\/8 fib daddr type (local|2) counter jump DOCKER$/) out++
            else bad=1
        }
        /(^|[[:space:]])dnat([[:space:]]|$)/ {
            if (!nat || chain!="DOCKER" || $0 !~ /^[[:space:]]*iifname != "[a-zA-Z0-9_.-]+" ip daddr 127[.]0[.]0[.]1 tcp dport [0-9]+ counter dnat to (10[.][0-9]+|172[.](1[6-9]|2[0-9]|3[01])|192[.]168)[.][0-9]+[.][0-9]+:[0-9]+$/) bad=1
            count++
        }
        END{if(bad || (count && (pre!=1 || out!=1)))exit 1}' "$tmp/live"; then fail bypass; fi
    awk '/^table / {incl=!(($2=="inet")&&($3=="latiao_outbound_guard"||$3=="latiao_traffic_filter"))} incl && NF' "$tmp/live" > "$tmp/other"
    others=$(sha "$tmp/other")
    number=$(awk '/^table /{n++} END{print n+0}' "$tmp/other")
}
in_use() {
    # Match only the reviewed public destinations. Unknown owners block,
    # including closing flows. TCP replies and proxy-owned sockets are exempt.
    awk -v tcp=',0015,0016,0017,0019,0087,008B,01BD,0913,0947,0D3D,15B3,170C,170D,1761,1762,1AE1,1AE2,1AE3,1AE4,1AE5,1AE6,1AE7,1AE8,1AE9,2063,2BCB,' -v udp=',0089,008A,076C,1AE1,1AE2,1AE3,1AE4,1AE5,1AE6,1AE7,1AE8,1AE9,2BCB,' '
    FILENAME==ARGV[1]{own[$1]=1;next}
    FILENAME==ARGV[2]{split($1,a,":"); if($1!~/^udp-/)listen[a[2]]=1;next}
    FNR==1{next}
    {
        split($2,a,":"); split($3,b,":"); k=b[1]; p=b[2]
        is_tcp=(FILENAME~/tcp/); if(p=="0000"||($10 in own)||(is_tcp&&a[2] in listen)) next
        if(length(k)==32 && substr(k,1,24)=="0000000000000000FFFF0000") k=substr(k,25)
        # The filter explicitly accepts loopback and private IPv4 before port rules.
        # /proc/net stores IPv4 words in host order on these little-endian machines.
        if(length(k)==8 && k~/(00|0A|7F|A8C0|1[0-9A-F]AC|FEA9|[4-7][0-9A-F]64|12C6|13C6|[EF][0-9A-F])$/) next
        if(length(k)==32 && (k=="00000000000000000000000001000000" || k~/^....([89AB].FE|..F[CDF])/)) next
        doc=(length(k)==8 ? k~/^(..0200C0|..6433C6|..7100CB)$/ : k~/^B80D0120/||k~/^..0.FF3F/)
        if(doc || index((is_tcp?tcp:udp), ","p",")) conflict=1
    }
    END{exit conflict?15:0}' "$tmp/fd" "$tmp/tcp" /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6 || {
        [ "$?" = 15 ] && fail destination_in_use
        fail socket_inspection
    }
}
is_active() {
    if [ "$manager" = systemd ]; then systemctl is-active --quiet "$1" 2>/dev/null
    else [ -x "/etc/init.d/$1" ] && svc status "$1" >/dev/null 2>&1; fi
}
no_legacy() {
    for path in "$base" "$guard" "$unit" /etc/init.d/"$old" /etc/systemd/system/"$old".service \
        "$xb_policy" /etc/xboard-node/outbound-guard.base.json; do absent "$path" || fail migration_required; done
    if grep -q "^table inet $legacy " "$tmp/live" || enabled "$old" || is_active "$old"; then fail legacy_active; fi
    for file in /etc/rc.local /etc/crontab /etc/nftables.conf /etc/cron.d/* /var/spool/cron/crontabs/root /etc/crontabs/root; do
        if [ -f "$file" ] && grep -q outbound-guard "$file"; then fail legacy_schedule; fi
    done
    for file in /etc/V2bX/route.json /etc/xboard-node/config.yml; do
        if [ -f "$file" ] && grep -Eq 'latiao-outbound-guard|outbound-guard[.]json' "$file"; then fail legacy_ref; fi
    done
}
headroom() {
    mem=$(awk '$1=="MemAvailable:"{print $2}' /proc/meminfo)
    limit=max
    if [ -r /sys/fs/cgroup/memory.max ]; then limit=$(cat /sys/fs/cgroup/memory.max); fi
    if [ "$limit" != max ]; then
        used=$(cat /sys/fs/cgroup/memory.current)
        cache=$(awk '$1=="inactive_file"{print $2+0}' /sys/fs/cgroup/memory.stat)
        available=$(((limit-used+${cache:-0}) / 1024))
        if [ "$available" -lt "$mem" ]; then mem=$available; fi
    fi
    [ -n "$mem" ] && [ "$mem" -ge 15000 ] || fail low_available
}
record() {
    idx=$((idx+1))
    before=-; after=-
    if ! absent "$1"; then
        regular "$1"
        cp -p "$1" "$backup/$idx.before"
        before=$(sha "$backup/$idx.before")
        [ "$before" = "$(sha "$1")" ] || fail drift
    fi
    if [ "$2" != - ]; then
        cp -p "$2" "$backup/$idx.after"
        if [ "$before" != - ]; then
            chown "$(stat -c %u:%g "$1")" "$backup/$idx.after"
            chmod "$(stat -c %a "$1")" "$backup/$idx.after"
        fi
        after=$(sha "$backup/$idx.after")
    fi
    printf '%s %s %s %s\n' "$idx" "$1" "$before" "$after" >> "$backup/manifest"
}
verify_assets() {
    regular "$backup/manifest"
    regular "$backup/sums"
    (cd "$backup" && sha256sum -c sums >/dev/null)
    while read -r i path before after; do
        live=-
        if ! absent "$path"; then regular "$path"; live=$(sha "$path"); fi
        if [ "$1" = before ]; then [ "$live" = "$before" ] || fail before_drift
        elif [ "$1" = after ]; then [ "$live" = "$after" ] || fail after_drift
        else [ "$live" = "$before" ] || [ "$live" = "$after" ] || fail concurrent_change; fi
    done < "$backup/manifest"
}
set_files() {
    while read -r i path before after; do
        live=-
        if ! absent "$path"; then regular "$path"; live=$(sha "$path"); fi
        [ "$live" != "$after" ] || continue
        [ "$live" = "$before" ] || fail concurrent_change
        if [ "$after" = - ]; then rm -f "$path"
        else
            [ "$(sha "$backup/$i.after")" = "$after" ] || fail bad_copy
            copy_atomic "$backup/$i.after" "$path"
        fi
    done < "$backup/manifest"
}
watchdog() {
    # A single five-minute safety window. It exits as soon as the transaction is resolved.
    echo "$$" > "$backup/waiter"
    end=$(($(cut -d. -f1 /proc/uptime)+300))
    while [ "$(cut -d. -f1 /proc/uptime)" -lt "$end" ]; do
        if [ -f "$backup/confirmed" ] || [ -f "$backup/disabled" ] || [ -f "$backup/aborted" ]; then exit 0; fi
        sleep 2
    done
    exec /bin/sh "$backup/controller" auto
}
armed() {
    if [ "$manager" = systemd ]; then svc status "$timer.timer"
    else
        [ -s "$backup/waiter" ] && kill -0 "$(cat "$backup/waiter")" 2>/dev/null &&
            tr '\000' '\n' < /proc/"$(cat "$backup/waiter")"/cmdline | grep -Fxq "$backup/controller"
    fi
}
arm() {
    if [ "$manager" = systemd ]; then
        systemd-run --unit="$timer" --on-active=5min --timer-property=AccuracySec=1s \
            /bin/sh "$backup/controller" auto >/dev/null
    else
        setsid nohup /bin/sh "$backup/controller" wait 9>&- </dev/null >/dev/null 2>&1 &
        sleep 1
    fi
    armed || fail timer_not_ready
}
disarm() {
    if [ "$manager" = systemd ]; then
        if armed; then svc stop "$timer.timer"; fi
        if is_active "$timer.service" && [ "$action" != auto ]; then fail pending_action; fi
    else
        for round in 1 2 3 4; do
            if ! armed; then break; fi
            sleep 1
        done
    fi
    if armed && [ "$action" != auto ]; then fail timer_running; fi
}
# Persist the contents before exposing a new name, even on first creation.
copy_atomic() {
    parent=$(dirname "$2")
    private_dir "$parent"
    temp=$(mktemp "$parent/.filter950.XXXXXXXX")
    if ! cp -p "$1" "$temp" || ! cmp -s "$temp" "$1" ||
        ! sync "$temp" || ! mv -f "$temp" "$2"; then
        rm -f "$temp"
        fail copy_failure
    fi
    sync "$parent"
}

xb_policy=/etc/xboard-node/outbound-guard.json
base_dir=/var/lib/latiao-maintenance
backup=$base_dir/traffic-filter-local
config=/etc/$new
lock=/run/$new.lock
txn=$backup.upgrade
watch_pid=/run/$new.watch.pid
last_check=/run/$new.last-check

[ "$(id -u)" = 0 ] || fail require_root
need() {
    missing=
    for program do
        if ! command -v "$program" >/dev/null; then
            echo "缺少命令 $program" >&2
            missing=${missing:-$program}
        fi
    done
    [ -z "$missing" ] || fail "missing_$missing"
}
# Package selection is deliberately narrower than the capability-based
# fallback for existing Linux callers. Never source a host configuration.
platform() {
    need awk uname
    case $(uname -m) in
        x86_64|i?86|aarch64|arm*l|riscv64|ppc64le) ;;
        *) fail unsupported_architecture ;;
    esac
    distro=$(awk -F= '
        {gsub(/["\047]/,"",$2)}
        $1=="ID" {id=$2}
        $1=="VERSION_ID" {ver=$2}
        END {
            if (ver !~ /^[0-9]+([.][0-9]+)*$/) exit 1
            split(ver,v,"[.]")
            if (id=="debian" && (v[1]+0==12 || v[1]+0==13)) print id
            else if (id=="alpine" && (v[1]+0>3 || (v[1]+0==3 && v[2]+0>=20))) print id
            else print "other"
        }' /etc/os-release) || fail unknown_system
    if [ "$manager" = systemd ]; then
        need systemctl systemd-run
        systemctl show -p Version --value >/dev/null || fail systemd_unavailable
    else
        need rc-service rc-update rc-status supervise-daemon
        [ -x /sbin/openrc-run ] && [ -x /etc/init.d/localmount ] &&
            rc-status -r >/dev/null || fail openrc_unavailable
    fi
}
vacant() {
    for path in "$runner" "$config" /etc/init.d/"$new" /etc/systemd/system/"$new".service \
        "$previous" "$previous-portable" "$base_dir/traffic-filter-install" "$base" "$guard" "$unit" \
        "$xb_policy" /etc/xboard-node/outbound-guard.base.json; do
        absent "$path" || fail existing_install
    done
    if enabled "$new" || is_active "$new" || enabled "$old" || is_active "$old"; then fail existing; fi
}
available_for_packages() {
    absent "$backup" && absent "$txn" || fail existing_install
    vacant
}
# Only an explicit, fresh install may invoke the distribution package manager.
# Keep package transactions out of the filter installation timeout.
prepare_packages() (
    umask 022
    set --
    command -v nft >/dev/null || set -- "$@" nftables
    if [ "$distro" = debian ]; then
        command -v flock >/dev/null && command -v unshare >/dev/null || set -- "$@" util-linux
        command -v timeout >/dev/null || set -- "$@" coreutils
    elif [ "$distro" = alpine ]; then
        command -v flock >/dev/null || set -- "$@" flock
        command -v unshare >/dev/null && command -v setsid >/dev/null || set -- "$@" util-linux-misc
        command -v timeout >/dev/null || set -- "$@" coreutils
    else
        return 0
    fi
    [ "$#" -gt 0 ] || return 0
    available_for_packages
    # Serialize the bootstrap even on images where flock itself is missing.
    if command -v flock >/dev/null; then
        absent "$lock" || regular "$lock"
        exec 9>>"$lock"
        flock -n 9 || fail locked
    else
        mkdir -m700 "$lock.bootstrap" || fail locked
        trap 'rmdir "$lock.bootstrap"' EXIT
    fi
    available_for_packages
    if command -v nft >/dev/null; then
        tables=$(nft list tables) || fail nft_unavailable
        if printf '%s\n' "$tables" | grep -Eq "^table inet ($table|$legacy)$"; then fail existing; fi
    fi
    echo "本次将从系统软件源安装 $*，失败请检查本机软件源后重试。" >&2
    if [ "$distro" = debian ]; then
        need apt-get
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o Acquire::Retries=1 -o Acquire::http::Timeout=20 update
        apt-get -y --no-install-recommends --no-upgrade --no-remove install "$@"
    else
        need apk
        apk add --no-cache "$@"
    fi
)
case "$action" in prepare|install|check) platform ;; esac
if [ "$action" = prepare ]; then
    prepare_packages
    exit 0
fi
if [ "$action" = watch ] || [ "$action" = repair ]; then
    [ "$0" = "$backup/controller" ] || fail internal_only
fi
if [ "$action" = watch ]; then
    # The init system owns this loop. Each pass is bounded and releases the lock.
    echo "$$" > "$watch_pid"
    while sleep 30; do
        [ -f "$backup/confirmed" ] && absent "$disabled" || continue
        timeout -k 2 20 /bin/sh "$0" repair || printf 'filter self-check failed\n' >&2
    done
    exit 1
fi
need nft flock timeout sha256sum cmp stat readlink mktemp cat cut grep rm
case "$action" in
    install|check)
        need awk date sort dirname mkdir cp mv chmod touch sleep sync
        timeout -k 1 2 sh -c 'exit 0' || fail unsupported_timeout
        (exec 8</etc/os-release; flock -sn 8) || fail unsupported_flock ;;
    status|metrics) need awk date sort ;;
    rollback|auto) need dirname cp mv touch sync ;;
esac
if [ "$manager" = systemd ]; then need systemctl
else need rc-service rc-update; fi
case "$action" in
    wait|auto)
        [ "$0" = "$backup/controller" ] || fail internal_only
        if [ "$action" = wait ]; then watchdog; fi ;;
esac

# The timer and the fleet installer use the same lock. No persistent lock on reads.
if ! absent "$base_dir"; then private_dir "$base_dir"; fi
if ! absent "$backup"; then private_dir "$backup"; fi
if ! absent "$config"; then private_dir "$config"; fi
released() {
    case "$1" in
        b978eb460a690d500c31bcca36350e07e3a8cd577ac419e14bdf4d97e24010c8|\
        aa2f9202cbdc6124570ddd8bc350fda01594355769acc95214cfa1aaf829548e|\
        2026be368b1195f663ac5a50f1e8c79912b67895e86e415b3b813bd4dbfe805e|\
        5d4a3a29cda70960ba8bb07326df48b00a114b050b905703c833099cadfd4dc9|\
        7b263a95fc11ef1d532dce7fd9c2fb9ba14f069d2603867848d3863bb6d306ea) ;;
        *) fail different_installer ;;
    esac
}
# A fresh download can maintain an earlier standalone installation. Run its
# own verified controller, which takes the lock and checks its exact assets.
case "$action" in
    status|metrics|rollback)
        if ! absent "$backup" && [ "$0" != "$backup/controller" ]; then
            regular "$backup/controller"
            regular "$backup/sums"
            saved=$(sha "$backup/controller")
            grep -Fxq "$saved  controller" "$backup/sums" || fail controller_changed
            if ! cmp -s "$0" "$backup/controller"; then
                released "$saved"
                [ "$action" != metrics ] || fail metrics_unsupported
            fi
            if [ "$action" = status ]; then
                echo "下载程序 $(sha "$0" | cut -c1-12) / 已装程序 $(printf %.12s "$saved")" >&2
            fi
            exec /bin/sh "$backup/controller" "$action"
        fi ;;
esac
absent "$lock" || regular "$lock"
case "$action" in
    check|status|metrics) if ! absent "$lock"; then exec 9<"$lock"; flock -sn 9 || fail locked; fi ;;
    repair) exec 9>>"$lock"; flock -n 9 || exit 0 ;;
    rescue)
        [ "$0" = "$txn/controller" ] || fail internal_only
        exec 9>>"$lock"
        echo "$$" > "$txn/ready"
        timeout 210 flock 9 || fail locked ;;
    auto) exec 9>>"$lock"; timeout 210 flock 9 || fail locked ;;
    *) exec 9>>"$lock"; flock -n 9 || fail locked ;;
esac
tmp=$(mktemp -d /run/filter-local.XXXXXXXX)
recovery=0
build=
checked=0
cleanup() {
    code=$?
    trap - 0 HUP INT TERM
    # Only completed inspections count. Reads, lock contention and skips do not.
    if [ "$checked" = 1 ]; then
        date +%s > "$tmp/stamp" && mv "$tmp/stamp" "$last_check" || echo "self-check timestamp unavailable" >&2
    fi
    if [ "$recovery" = upgrade ]; then
        restore_upgrade
    elif [ "$recovery" = 1 ]; then
        exec 9>&-
        /bin/sh "$backup/controller" auto || printf 'step=rollback_failed\n' >&2
    fi
    if [ -n "$build" ]; then rm -rf "$build"; fi
    rm -rf "$tmp"
    exit "$code"
}
trap cleanup 0
trap 'checked=0; exit 43' HUP INT TERM

# No dependency on a specific proxy or the fleet collector. Unknown sockets
# get no exemption. Limit this to the same host-only path as the managed rules.
snapshot() {
    rule_snapshot
    no_legacy
    : > "$tmp/fd"
    awk '$4=="0A"{print $2}' /proc/net/tcp /proc/net/tcp6 > "$tmp/listeners"
    sort -u "$tmp/listeners" > "$tmp/tcp"
    echo "$others $(sha "$tmp/tcp")" > "$tmp/layout"
}
read_counters() {
    "$runner" metrics > "$tmp/counters"
    [ "$(grep -c '_total{' "$tmp/counters")" = 10 ] || fail counter_coverage
}
healthy() {
    is_active "$new" || fail inactive
    read_counters
}
owned() {
    if absent "$backup"; then fail no_local_install; fi
    regular "$backup/controller"
    cmp -s "$0" "$backup/controller" || fail different_installer
}
close_local() {
    owned
    if [ "$action" = auto ] && ! absent "$backup/confirmed"; then return 0; fi
    if ! absent "$backup/begun"; then
        if [ "$action" = rollback ]; then
            if [ -f "$backup/confirmed" ]; then verify_assets after; else verify_assets either; fi
        fi
        # Never delete an unrelated or manually replaced table.
        tables=$(nft list tables)
        if printf '%s\n' "$tables" | grep -qx "table inet $table"; then
            nft -nst list table inet "$table" > "$tmp/current"
            cmp -s "$tmp/current" "$backup/current" || fail table_changed
        fi
        if absent "$disabled"; then
            if [ "$action" = auto ]; then echo fault; else echo manual; fi > "$tmp/off"
            copy_atomic "$tmp/off" "$disabled"
        fi
        if [ -f "$tmp/current" ]; then nft delete table inet "$table"; fi
        if enabled "$new"; then svc disable "$new"; fi
        if is_active "$new"; then svc stop "$new"; fi
        tables=$(nft list tables)
        if printf '%s\n' "$tables" | grep -qx "table inet $table" ||
            enabled "$new" || is_active "$new"; then fail not_disabled; fi
        touch "$backup/disabled"
    else
        touch "$backup/aborted"
    fi
    if absent "$backup/confirmed"; then disarm; fi
    echo "disabled $new_version"
}
case "$action" in
    auto|rollback) close_local; exit ;;
esac

write_rules() {
    cat <<'NEW_RULES'
table inet latiao_traffic_filter {
 counter high_risk_port { }
 counter blocked_cidr { }
 counter ssh_rdp_brute { }
 counter remote_brute { }
 counter ssh_target { }
 counter ssh_host { }
 counter rdp_target { }
 counter rdp_host { }
 counter remote_target { }
 counter remote_host { }
 set ssh_ip { type ipv4_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set ssh_ip6 { type ipv6_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set rdp_ip { type ipv4_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set rdp_ip6 { type ipv6_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set remote_ip { type ipv4_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set remote_ip6 { type ipv6_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 chain deny_quota {
  ct status confirmed drop
  meta l4proto tcp reject with tcp reset
  drop
 }
 chain deny_login {
  limit rate 6/minute burst 6 packets log prefix "LATIAO_OUT_GUARD_BRUTE: "
  counter name "ssh_rdp_brute" goto deny_quota
 }
 chain deny_remote { counter name "remote_brute" goto deny_quota; }
 chain ssh_all {
  limit rate 14/minute burst 44 packets accept
  counter name "ssh_host" goto deny_login
 }
 chain ssh {
  update @ssh_ip { ip daddr limit rate 6/minute burst 22 packets } goto ssh_all
  update @ssh_ip6 { ip6 daddr limit rate 6/minute burst 22 packets } goto ssh_all
  counter name "ssh_target" goto deny_login
 }
 chain rdp_all {
  limit rate 270/hour burst 10 packets accept
  counter name "rdp_host" goto deny_login
 }
 chain rdp {
  update @rdp_ip { ip daddr limit rate 1/minute burst 3 packets } goto rdp_all
  update @rdp_ip6 { ip6 daddr limit rate 1/minute burst 3 packets } goto rdp_all
  counter name "rdp_target" goto deny_login
 }
 chain remote_all {
  limit rate 3/minute burst 9 packets accept
  counter name "remote_host" goto deny_remote
 }
 chain remote {
  update @remote_ip { ip daddr limit rate 1/minute burst 3 packets } goto remote_all
  update @remote_ip6 { ip6 daddr limit rate 1/minute burst 3 packets } goto remote_all
  counter name "remote_target" goto deny_remote
 }
 chain out {
  type filter hook output priority -10; policy accept;
  oifname "lo" accept
  ct state established,related accept
  ct direction reply accept
  ct state new ct direction original jump outbound
 }
 chain outbound {
  ip daddr { 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24 } counter name "blocked_cidr" reject
  ip6 daddr { 2001:db8::/32, 3fff::/20 } counter name "blocked_cidr" reject
  ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } accept
  ip6 daddr { ::/128, ::1/128, fc00::/7, fe80::/10, ff00::/8 } accept
  tcp dport { 25, 135, 139, 445, 2375, 11211, 6881-6889 } counter name "high_risk_port" reject with tcp reset
  udp dport { 137, 138, 1900, 11211, 6881-6889 } counter name "high_risk_port" drop
  tcp dport 22 tcp flags & (syn | ack | rst) == syn goto ssh
  tcp dport 3389 tcp flags & (syn | ack | rst) == syn goto rdp
  tcp dport { 21, 23, 2323, 5555, 5900, 5901, 5985, 5986, 8291 } tcp flags & (syn | ack | rst) == syn goto remote
 }
}
NEW_RULES
}
repair_table() {
    [ -f "$backup/confirmed" ] && absent "$disabled" && enabled "$new" || return 0
    checked=1
    if nft -nst list table inet "$table" > "$tmp/live" 2>/dev/null; then
        cmp -s "$tmp/live" "$backup/current" || fail table_changed
        return 0
    fi
    owned
    verify_assets after
    snapshot
    # Exclusive creation and rules in one transaction. Never merge into
    # another owner's table, even if it appears after the snapshot.
    {
        printf 'create table inet %s\n' "$table"
        write_rules
    } > "$tmp/restore"
    absent "$disabled" && enabled "$new" || return 0
    nft -f "$tmp/restore"
    "$runner" status
    echo "restored $new_version"
}
if [ "$action" = repair ]; then repair_table; exit 0; fi

make_assets() {
    write_rules > "$tmp/new.nft"
    unshare --net sh -ec '
        nft -f "$1/new.nft"
        nft -nst list table inet latiao_traffic_filter > "$1/current"
    ' preflight "$tmp"
    if absent "$backup"; then nft -c -f "$tmp/new.nft"; fi
    for feature in '192.0.2.0/24' '3fff::/20' '6881-6889' '5901' '11211' '270/hour' 'hook output' 'policy accept' 'flags dynamic,timeout' 'gc-interval'; do
        grep -Fq "$feature" "$tmp/current" || fail incompatible_kernel
    done
    [ "$(grep -c 'update @' "$tmp/current")" = 6 ] || fail unsupported_meters
    if grep -Eq 'elements =|^REFERENCE$' "$tmp/current"; then fail invalid_reference; fi
    cat > "$tmp/top" <<'FILTER_BEGIN'
#!/bin/sh
set -eu
PATH=/usr/sbin:/sbin:/usr/bin:/bin
export PATH
version=tf-d3a8d114c26fc03f
[ ! -e /etc/latiao-traffic-filter/disabled ] && [ ! -L /etc/latiao-traffic-filter/disabled ] || exit 41
[ "$(cat /etc/latiao-traffic-filter/state.json)" = '{"version":"tf-d3a8d114c26fc03f"}' ] || exit 41
case "${1:-}" in
 version) echo "$version"; exit 0 ;;
 start|status|metrics) ;;
 *) exit 64 ;;
esac
tables=$(nft list tables)
case "$tables" in *"table inet latiao_outbound_guard"*) exit 41;; esac
if [ "$1" = start ] && ! printf '%s\n' "$tables" | grep -qx 'table inet latiao_traffic_filter'; then
 nft -f - <<'RULES'
table inet latiao_traffic_filter {
 counter high_risk_port { }
 counter blocked_cidr { }
 counter ssh_rdp_brute { }
 counter remote_brute { }
 counter ssh_target { }
 counter ssh_host { }
 counter rdp_target { }
 counter rdp_host { }
 counter remote_target { }
 counter remote_host { }
 set ssh_ip { type ipv4_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set ssh_ip6 { type ipv6_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set rdp_ip { type ipv4_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set rdp_ip6 { type ipv6_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set remote_ip { type ipv4_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 set remote_ip6 { type ipv6_addr; flags dynamic,timeout; size 256; timeout 240s; gc-interval 30s; }
 chain deny_quota {
  ct status confirmed drop
  meta l4proto tcp reject with tcp reset
  drop
 }
 chain deny_login {
  limit rate 6/minute burst 6 packets log prefix "LATIAO_OUT_GUARD_BRUTE: "
  counter name "ssh_rdp_brute" goto deny_quota
 }
 chain deny_remote { counter name "remote_brute" goto deny_quota; }
 chain ssh_all {
  limit rate 14/minute burst 44 packets accept
  counter name "ssh_host" goto deny_login
 }
 chain ssh {
  update @ssh_ip { ip daddr limit rate 6/minute burst 22 packets } goto ssh_all
  update @ssh_ip6 { ip6 daddr limit rate 6/minute burst 22 packets } goto ssh_all
  counter name "ssh_target" goto deny_login
 }
 chain rdp_all {
  limit rate 270/hour burst 10 packets accept
  counter name "rdp_host" goto deny_login
 }
 chain rdp {
  update @rdp_ip { ip daddr limit rate 1/minute burst 3 packets } goto rdp_all
  update @rdp_ip6 { ip6 daddr limit rate 1/minute burst 3 packets } goto rdp_all
  counter name "rdp_target" goto deny_login
 }
 chain remote_all {
  limit rate 3/minute burst 9 packets accept
  counter name "remote_host" goto deny_remote
 }
 chain remote {
  update @remote_ip { ip daddr limit rate 1/minute burst 3 packets } goto remote_all
  update @remote_ip6 { ip6 daddr limit rate 1/minute burst 3 packets } goto remote_all
  counter name "remote_target" goto deny_remote
 }
 chain out {
  type filter hook output priority -10; policy accept;
  oifname "lo" accept
  ct state established,related accept
  ct direction reply accept
  ct state new ct direction original jump outbound
 }
 chain outbound {
  ip daddr { 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24 } counter name "blocked_cidr" reject
  ip6 daddr { 2001:db8::/32, 3fff::/20 } counter name "blocked_cidr" reject
  ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } accept
  ip6 daddr { ::/128, ::1/128, fc00::/7, fe80::/10, ff00::/8 } accept
  tcp dport { 25, 135, 139, 445, 2375, 11211, 6881-6889 } counter name "high_risk_port" reject with tcp reset
  udp dport { 137, 138, 1900, 11211, 6881-6889 } counter name "high_risk_port" drop
  tcp dport 22 tcp flags & (syn | ack | rst) == syn goto ssh
  tcp dport 3389 tcp flags & (syn | ack | rst) == syn goto rdp
  tcp dport { 21, 23, 2323, 5555, 5900, 5901, 5985, 5986, 8291 } tcp flags & (syn | ack | rst) == syn goto remote
 }
}
RULES
fi
live=$(nft -nst list table inet latiao_traffic_filter)
expected=$(cat <<'REFERENCE'
FILTER_BEGIN
    cat > "$tmp/bottom" <<'FILTER_END'
REFERENCE
)
[ "$live" = "$expected" ] || exit 42
[ "$1" = metrics ] || exit 0
values=$(nft -nt list counters table inet latiao_traffic_filter)
printf '%s\n' "$values" | awk -v version="$version" -v stamp="$(date +%s)" '
 $1=="counter" { key=$2 }
 $1=="packets" && $2~/^[0-9]+$/ { seen[key]++; count[key]=$2; key="" }
 END {
   n=split("high_risk_port blocked_cidr ssh_rdp_brute remote_brute ssh_target ssh_host rdp_target rdp_host remote_target remote_host", names," ")
   for(i=1;i<=n;i++) if(seen[names[i]]!=1) exit 43
   printf "latiao_traffic_filter_info{version=\"%s\",firewall_backend=\"nftables\",proxy_backend=\"host-only\"} 1\n",version
   print "latiao_traffic_filter_active 1"
   for(i=1;i<=4;i++)
     printf "latiao_traffic_filter_dropped_packets_total{reason=\"%s\"} %s\n",names[i],count[names[i]]
   for(i=5;i<=n;i++) {
     split(names[i],a,"_")
     printf "latiao_traffic_filter_denied_total{group=\"%s\",stage=\"%s\"} %s\n",a[1],a[2],count[names[i]]
   }
   print "latiao_traffic_filter_sample_timestamp_seconds",stamp
 }'
FILTER_END
    cat "$tmp/top" "$tmp/current" "$tmp/bottom" > "$tmp/runner"
    chmod 755 "$tmp/runner"
    sh -n "$tmp/runner"
    printf '{"version":"%s"}\n' "$new_version" > "$tmp/state"
    if [ "$manager" = systemd ]; then
        cat > "$tmp/boot" <<UNIT
[Unit]
Description=Node outbound traffic filter and self-check
DefaultDependencies=no
After=local-fs.target nftables.service
Before=network-pre.target shutdown.target
Wants=network-pre.target
Conflicts=shutdown.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=exec
ExecStartPre=$runner start
ExecStart=/bin/sh $backup/controller watch
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
        chmod 644 "$tmp/boot"
    else
        cat > "$tmp/boot" <<UNIT
#!/sbin/openrc-run
description="Node outbound traffic filter and self-check"
depend() { need localmount; after nftables; before net; }
supervisor=supervise-daemon
command=/bin/sh
command_args="$backup/controller watch"
respawn_delay=5
respawn_max=5
respawn_period=60
start_pre() { $runner start; }
UNIT
        chmod 755 "$tmp/boot"
    fi
}

# The supported standalone controllers share the same policy. Do not trust
# the rule version alone: a managed or locally edited install is not ours.
upgrade_source() {
    released "$(sha "$backup/controller")"
    for path in "$previous" "$previous-portable" "$base_dir/traffic-filter-install"; do
        absent "$path" || fail existing_install
    done
    absent "$backup/disabled" || fail disabled
    # The third recorded asset is the boot unit.
    cmp -s "$backup/3.after" "$boot" || fail boot_changed
}
save_bundle() (
    backup=$1
    mkdir -m700 "$backup"
    idx=0
    record "$runner" "$tmp/runner"
    record "$config/state.json" "$tmp/state"
    record "$boot" "$tmp/boot"
    cp "$tmp/layout" "$tmp/current" "$backup/"
    cp "$0" "$backup/controller"
    chmod 600 "$backup/controller"
    (cd "$backup" && sha256sum manifest layout current controller ./*.after > sums)
    verify_assets before
    sync "$backup"/* "$backup"
)
finish_upgrade() {
    # Rename is the commit point. A waiting recovery process sees either
    # the whole transaction or no transaction, never a half-removed backup.
    done_dir=$(mktemp -d "$base_dir/.filter-done.XXXXXXXX")
    mv "$txn" "$done_dir/finished"
    recovery=0
    sync "$base_dir"
    rm -rf "$done_dir"
}
restore_upgrade() {
    private_dir "$txn"
    regular "$txn/controller"
    cmp -s "$0" "$txn/controller" || fail different_installer
    if ! absent "$txn/old"; then
        private_dir "$txn/old"
        (cd "$txn/old" && sha256sum -c sums >/dev/null)
        if ! absent "$backup"; then
            private_dir "$backup"
            owned
            verify_assets either
            svc stop "$new"
            copy_atomic "$txn/old/3.after" "$boot"
            mv "$backup" "$txn/failed"
        fi
        mv "$txn/old" "$backup"
    fi
    upgrade_source
    verify_assets after
    reload
    if absent "$disabled" && enabled "$new"; then
        svc start "$new"
        healthy
    fi
    finish_upgrade
    echo "restored previous installation / 已恢复 $(sha "$backup/controller" | cut -c1-12)，请运行 sh install.sh status 核验。" >&2
}
if [ "$action" = rescue ]; then
    [ -f "$txn/ready" ] && [ "$(cat "$txn/ready")" = "$$" ] || exit 0
    restore_upgrade
    exit 0
fi
upgrade() {
    need unshare setsid nohup sleep chown
    headroom
    make_assets
    # The live kernel table and counters stay in place throughout the swap.
    cmp -s "$tmp/current" "$backup/current" && cmp -s "$tmp/runner" "$runner" &&
        cmp -s "$tmp/state" "$config/state.json" || fail policy_changed
    if [ "$action" = check ]; then echo "upgrade-ready $new_version"; return; fi
    [ "$action" = install ] || fail invalid_action
    build=$(mktemp -d "$base_dir/.filter-build.XXXXXXXX")
    save_bundle "$build/next"
    touch "$build/next/begun" "$build/next/confirmed"
    cp "$0" "$build/controller"
    sync "$build/controller" "$build/next" "$build"
    mv "$build" "$txn"
    sync "$base_dir"
    build=
    # Parent holds the operation lock. On a hard interruption the detached
    # helper acquires it and restores the old service, never disabling rules.
    setsid nohup /bin/sh "$txn/controller" rescue 9>&- </dev/null >/dev/null 2>&1 &
    for attempt in 1 2 3 4 5; do
        [ -s "$txn/ready" ] && break
        sleep 1
    done
    [ -s "$txn/ready" ] && kill -0 "$(cat "$txn/ready")" || fail recovery_not_ready
    verify_assets after
    enabled "$new" && absent "$disabled" || fail disabled
    healthy
    recovery=upgrade
    svc stop "$new"
    absent "$disabled" && enabled "$new" || fail disabled
    mv "$backup" "$txn/old"
    mv "$txn/next" "$backup"
    sync "$base_dir" "$txn"
    set_files
    verify_assets after
    reload
    svc start "$new"
    enabled "$new" || fail not_enabled
    healthy
    snapshot
    cmp -s "$tmp/layout" "$backup/layout" || fail service_drift
    finish_upgrade
    echo "upgraded $new_version"
}

# Check the actual watch process independently of the rules left in the kernel.
watching() {
    is_active "$new" && [ -s "$watch_pid" ] || return 1
    pid=$(cat "$watch_pid") || return 1
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    printf '/bin/sh\000%s/controller\000watch\000' "$backup" | cmp -s - "/proc/$pid/cmdline"
}
observe() {
    watcher=0
    if watching; then watcher=1; fi
    last=0
    if ! absent "$last_check"; then
        last=$(cat "$last_check")
        case "$last" in ''|*[!0-9]*) fail invalid_self_check_time ;; esac
    fi
    script_version=$(sha "$backup/controller" | cut -c1-12)
    off=0
    if ! absent "$disabled"; then off=1; fi
    active=0
    tables=$(nft list tables)
    if printf '%s\n' "$tables" | grep -qx "table inet $table"; then
        nft -nst list table inet "$table" > "$tmp/observed"
        if cmp -s "$backup/current" "$tmp/observed"; then
            read_counters
            active=1
        fi
    fi
}
emit_metrics() {
    if [ "$active" = 1 ]; then
        cat "$tmp/counters"
    else
        stamp=$(date +%s)
        printf 'latiao_traffic_filter_info{version="%s",firewall_backend="nftables",proxy_backend="host-only"} 1\n' "$new_version"
        echo 'latiao_traffic_filter_active 0'
        echo "latiao_traffic_filter_sample_timestamp_seconds $stamp"
    fi
    printf 'latiao_traffic_filter_script_info{version="%s"} 1\n' "$script_version"
    echo "latiao_traffic_filter_watcher_up $watcher"
    echo "latiao_traffic_filter_disabled $off"
    echo "latiao_traffic_filter_last_self_check_timestamp_seconds $last"
}
if ! absent "$txn"; then
    [ "$action" = install ] || fail pending_upgrade
    restore_upgrade
fi
case "$action" in
    status|metrics)
        owned
        [ -f "$backup/confirmed" ] || fail incomplete_install
        verify_assets after
        observe
        if [ "$action" = metrics ]; then emit_metrics; exit 0; fi
        echo "已装脚本 $script_version / 规则 $new_version / 过滤生效 $active / 自检运行 $watcher / 停用 $off / 最近自检 $last" >&2
        [ "$off" = 0 ] || fail disabled
        snapshot
        enabled "$new" || fail not_enabled
        [ "$watcher" = 1 ] || fail inactive
        [ "$active" = 1 ] || fail table_changed
        echo "active $new_version"
        cat "$tmp/counters"
        exit 0 ;;
esac
absent "$disabled" || fail disabled
snapshot
if [ -f "$backup/confirmed" ]; then
    regular "$backup/controller"
    same=1
    if ! cmp -s "$0" "$backup/controller"; then
        same=0
        upgrade_source
    fi
    verify_assets after
    enabled "$new" || fail not_enabled
    healthy
    if [ "$same" = 0 ]; then
        upgrade
        exit 0
    fi
    echo "active $new_version"
    exit 0
fi

# Only this exact installer can finish a fresh install after a new boot.
# Neither a manual stop nor the five-minute safety rollback is a power loss.
resume_source() {
    owned
    regular "$backup/installing"
    absent "$backup/aborted" && absent "$backup/disabled" && absent "$backup/confirmed" &&
        absent "$previous" && absent "$previous-portable" && absent "$base_dir/traffic-filter-install" &&
        absent "$backup/1.before" && absent "$backup/2.before" && absent "$backup/3.before" ||
        fail incomplete_install
    started=$(cat "$backup/installing")
    [ -n "$started" ] && [ "$started" != "$(cat /proc/sys/kernel/random/boot_id)" ] || fail incomplete_install
    verify_assets either
}
confirm_install() {
    if [ "$manager" = systemd ]; then sync /etc/systemd/system/multi-user.target.wants
    else sync /etc/runlevels/default; fi
    mv "$backup/installing" "$backup/confirmed"
    recovery=0
    sync "$backup"
}
fresh() {
    if [ "$resume" = 0 ]; then vacant
    else
        resume_source
        if enabled "$new" || is_active "$new"; then fail existing; fi
    fi
    if grep -q "^table inet $table " "$tmp/live"; then fail existing; fi
}
resume=0
if ! absent "$backup"; then
    [ "$action" = install ] && [ -f "$backup/installing" ] || fail incomplete_install
    resume=1
    resume_source
    if enabled "$new"; then
        # Power was lost between enabling the unit and recording success.
        verify_assets after
        healthy
        confirm_install
        echo "active $new_version"
        exit 0
    fi
fi
fresh
need unshare
if [ "$manager" = systemd ]; then
    for job in "$timer.service" "$timer.timer" "$new-revert.timer" "$new-revert.service" "$new.service"; do
        if [ "$resume" = 1 ] && [ "$job" = "$new.service" ] && [ -f "$boot" ]; then continue; fi
        [ "$(systemctl show -p LoadState --value "$job")" = not-found ] || fail previous_job
    done
else
    need setsid nohup tr
fi
for path in /etc /usr/local /var/lib "$(dirname "$boot")"; do private_dir "$path"; done
if ! absent /usr/local/lib; then private_dir /usr/local/lib; fi
headroom
in_use
make_assets
if [ "$action" = check ]; then echo "ready $new_version"; exit 0; fi
[ "$action" = install ] || fail invalid_action

if absent "$base_dir"; then mkdir -m700 "$base_dir"; fi
if absent /usr/local/lib; then mkdir -m755 /usr/local/lib; fi
if [ "$resume" = 0 ]; then
    build=$(mktemp -d "$base_dir/.filter-build.XXXXXXXX")
    save_bundle "$build/next"
    cat /proc/sys/kernel/random/boot_id > "$build/next/installing"
    sync "$build/next/installing" "$build/next"
    mv "$build/next" "$backup"
    sync "$base_dir"
else
    cmp -s "$tmp/current" "$backup/current" && cmp -s "$tmp/runner" "$backup/1.after" &&
        cmp -s "$tmp/state" "$backup/2.after" && cmp -s "$tmp/boot" "$backup/3.after" || fail policy_changed
fi
recovery=1
arm
snapshot
fresh
cmp -s "$tmp/layout" "$backup/layout" || fail service_drift
in_use
armed || fail timer_not_ready
if absent "$config"; then mkdir -m700 "$config"; fi
touch "$backup/begun"
set_files
verify_assets after
reload
svc start "$new"
healthy
snapshot
cmp -s "$tmp/layout" "$backup/layout" || fail service_drift
armed || fail expired
svc enable "$new"
enabled "$new" || fail enable_failed
healthy
armed || fail expired
confirm_install
disarm
echo "active $new_version"
echo "请使用同一安装入口核验或停用过滤。运行 sh install.sh status 或 sh install.sh rollback"
LOCAL_FILTER_END
    case "${1:-}" in
        prepare) exit 64 ;;
        install|--apply)
            [ "$#" -eq 1 ] || exit 64
            /bin/sh "$work/controller" prepare </dev/null
            timeout -k 10 175 /bin/sh "$work/controller" "$@" </dev/null ;;
        *) /bin/sh "$work/controller" "$@" </dev/null ;;
    esac
}
run_filter "$@"
