#!/bin/sh
# Xboard-Node-QMM installer
# SPDX-License-Identifier: MPL-2.0
set +x
set -eu
umask 077
# Parse the whole payload before running it. Never persist caller arguments.
run_entry() {
    qmm_program=$(cat <<'QMM_PROGRAM'
#!/bin/sh
# Xboard-Node-QMM installer
# SPDX-License-Identifier: MPL-2.0
set +x
set -eu
umask 077
repo='qmmcloud/mysh'
release='1.0-rc3'
assets="https://github.com/$repo/releases/download/xboard-node-v1.0-rc3"
entry="https://raw.githubusercontent.com/$repo/main/xboard-node/install.sh"
root=/etc/xboard-node
conf=$root/config.yml
unit=xboard-node.service
service=/etc/systemd/system/$unit
node=/usr/local/bin/xboard-node
cli=/usr/local/bin/xbctl
link=/usr/bin/xbctl
self=$root/install.sh
action="" mode="" panel="" machine="" id="" local_node="" local_cli=""
token=${XBOARD_INSTALL_TOKEN:-}
unset XBOARD_INSTALL_TOKEN
version=latest kernel=singbox port=65530 force=0 purge=0 yes=0 no_rollback=0
node_type="" memlimit="" gogc="" init=systemd
stage="" backup="" armed=0 replacing=0 probe="" files=""
fail() { echo "Xboard-Node-QMM: $1" >&2; exit 1; }
preserve() { fail "$1. Existing files and service retained; check ownership, version and service state before retrying"; }
require_commands() {
    missing=
    for tool do
        command -v "$tool" >/dev/null || missing="$missing $tool"
    done
    [ -z "$missing" ] || fail "Missing command:$missing. Restore the required tools and retry"
}

digest() {
    sum=$(sha256sum < "$1") || return 1
    printf '%s' "${sum%% *}"
}

read_platform() {
    os=unknown os_version=unknown
    if [ -r /etc/os-release ]; then
        while IFS='=' read -r key_name value; do
            value=${value%\"}; value=${value#\"}
            case $key_name in ID) os=$value ;; VERSION_ID) os_version=$value ;; esac
        done </etc/os-release
    fi
    if [ "$action" != uninstall ]; then
        require_commands uname
        [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] || fail "Use a Linux amd64 host"
    fi
    if [ -d /run/systemd/system ]; then
        require_commands systemctl
    elif [ "$os" = alpine ] && [ -f /run/openrc/softlevel ]; then
        major=${os_version%%.*}; rest=${os_version#*.}; minor=${rest%%.*}
        case $major:$minor in *[!0-9:]*|:*|*:) fail "Unknown Alpine version" ;; esac
        [ "$major" -gt 3 ] || { [ "$major" -eq 3 ] && [ "$minor" -ge 20 ]; } || fail "Alpine 3.20 or newer required"
        init=openrc
        service=/etc/init.d/xboard-node
        require_commands rc-service rc-update supervise-daemon
    else
        fail "Running systemd or Alpine OpenRC required"
    fi
    echo "System: $os $os_version / $init; installer: QMM $release"
}

# Prefer curl. Alpine ships BusyBox wget with ssl_client. Never retry
# certificate or network failures through a different downloader.
choose_downloader() {
    if command -v curl >/dev/null; then fetch_tool=curl
    elif command -v wget >/dev/null; then
        case "$os" in
            alpine) command -v ssl_client >/dev/null || return 1 ;;
            debian) case $(wget --version 2>/dev/null) in *+https*) ;; *) return 1 ;; esac ;;
            *) return 1 ;;
        esac
        fetch_tool=wget
    else return 1; fi
    case "$os" in
        alpine|debian) [ -s /etc/ssl/certs/ca-certificates.crt ] || return 1 ;;
    esac
}

need_download() {
    choose_downloader && return 0
    if [ "$action" != check ]; then
        case "$os:${os_version%%.*}" in
            debian:12|debian:13)
                require_commands apt-get
                DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=1 -o Acquire::http::Timeout=20 \
                    -o Acquire::https::Timeout=20 -y --no-install-recommends --no-upgrade --no-remove install curl ca-certificates ||
                    fail "Could not install HTTPS tools. Check apt sources and package indexes" ;;
            alpine:*) require_commands apk; apk add --no-cache curl ca-certificates || fail "Could not install HTTPS tools" ;;
        esac
    fi
    choose_downloader || fail "Need curl or HTTPS wget and CA certificates. Install curl and ca-certificates or supply both local files"
}

# Keep the real service manager in charge. OpenRC must not inherit the installer lock.
enabled() {
    if [ "$init" = openrc ]; then [ -L /etc/runlevels/default/xboard-node ] && [ /etc/runlevels/default/xboard-node -ef "$service" ]
    else systemctl is-enabled --quiet "$unit"; fi
}
manage() {
    if [ "$init" = systemd ]; then systemctl "$1" "$unit" || return 1; return 0; fi
    case $1 in
        enable) rc-update add xboard-node default ;;
        disable) if enabled; then rc-update del xboard-node default; fi ;;
        start|stop) rc-service xboard-node "$1" 9>&- ;;
    esac
}
reload_units() { if [ "$init" = systemd ]; then systemctl daemon-reload; fi; }
active() {
    if [ "$init" = openrc ]; then rc-service xboard-node status >/dev/null 2>&1
    else systemctl is-active --quiet "$unit"; fi
}
running_node() {
    active || return 1
    if [ "$init" = openrc ]; then
        pid=$(rc-service xboard-node nodepid) || return 1
    else
        pid=$(systemctl show -p MainPID "$unit") || return 1
        pid=${pid#MainPID=}
    fi
    case $pid in ''|0|*[!0-9]*) return 1 ;; esac
    [ "/proc/$pid/exe" -ef "$node" ]
}
check_intent() {
    enabled || preserve "Service disabled"
    running_node || preserve "Service stopped or running another executable"
}

unit_text() {
    if [ "$init" = openrc ]; then
        cat <<'RC'
#!/sbin/openrc-run
description="Xboard-Node-QMM"
command=/usr/local/bin/xboard-node
command_args="-c /etc/xboard-node/config.yml"
directory=/etc/xboard-node
supervisor=supervise-daemon
respawn_delay=5
respawn_max=5
respawn_period=60
output_log=/var/log/xboard-node.log
error_log=/var/log/xboard-node.log
extra_commands="nodepid"
nodepid() { service_get_value child_pid; }
depend() { after net; }
start_pre() {
    # Never execute a credential file as shell code.
    while IFS= read -r pair || [ -n "$pair" ]; do
        case $pair in INSTANCE_*=*) export "$pair" || return 1 ;; esac
    done </etc/xboard-node/credentials.env
}
RC
    else
        cat <<'UNIT'
[Unit]
Description=Xboard-Node-QMM
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
WorkingDirectory=/etc/xboard-node
EnvironmentFile=-/etc/xboard-node/credentials.env
ExecStart=/usr/local/bin/xboard-node -c /etc/xboard-node/config.yml
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
UNIT
    fi
}

# Preserve existing drop-ins. Ask systemd about the merged unit instead of
# interpreting local settings or matching particular resource limits.
check_overrides() {
    [ -f "$service" ] || preserve "Unexpected systemd overrides without an installed service"
    # DropInPaths is a space-separated list. Never expand wildcards from it.
    set -f
    set -- $1
    set +f
    [ "$#" -gt 0 ] || preserve "Cannot identify systemd override paths"
    for drop do
        case "$drop" in /*.conf) ;; *) preserve "Cannot identify systemd override path" ;; esac
        [ -f "$drop" ] || preserve "Missing systemd override file"
        for path in "${drop%/*}" "$drop"; do
            [ ! -L "$path" ] && [ "$(stat -c %u "$path")" = 0 ] ||
                preserve "Unsafe systemd override owner or symlink"
            perms=$(stat -c %a "$path") || preserve "Cannot check systemd override permissions"
            [ "$((0$perms & 0022))" -eq 0 ] || preserve "Writable systemd override or directory"
        done
    done
    start=$(systemctl show -p ExecStart --value "$unit") || preserve "Cannot check ExecStart"
    case "$start" in
        "{ path=$node ; argv[]=$node -c $conf ; ignore_errors=no ; "*) ;;
        *) preserve "ExecStart differs from the standard node command or config path" ;;
    esac
    hooks=$(systemctl show --value -p ExecCondition -p ExecStartPre -p ExecStartPost \
        -p ExecStop -p ExecStopPost "$unit") || preserve "Cannot check service hooks"
    [ -z "$hooks" ] || preserve "Custom service start or stop hooks"
    [ "$(systemctl show -p WorkingDirectory "$unit")" = "WorkingDirectory=$root" ] ||
        preserve "Unexpected service working directory"
    [ "$(systemctl show -p EnvironmentFiles "$unit")" = "EnvironmentFiles=$root/credentials.env (ignore_errors=yes)" ] ||
        preserve "Unexpected service credential file settings"
    user=$(systemctl show -p User "$unit") || preserve "Cannot check service user"
    case "$user" in User=|User=root|User=0) ;; *) preserve "Unexpected service user" ;; esac
}

inspect() {
    kind=fresh
    refresh=
    [ ! -L "$root" ] && [ ! -L "$root/backups" ] || preserve "Unexpected configuration symlink"
    if [ -e "$root" ]; then
        [ -d "$root" ] && [ "$(stat -c %u "$root")" = 0 ] || preserve "Unexpected configuration owner"
        perms=$(stat -c %a "$root") || preserve "Cannot check configuration directory"
        [ "$((0$perms & 0022))" -eq 0 ] || preserve "Unsafe configuration directory permissions"
    fi
    for path in "$conf" "$root/credentials.env" "$root/install-meta.json" "$service" "$node" "$cli" "$self"; do
        [ ! -L "$path" ] || preserve "Unexpected symlink $path"
        if [ -e "$path" ]; then
            [ -f "$path" ] && [ "$(stat -c %u "$path")" = 0 ] || preserve "Unexpected path $path"
        fi
    done
    if [ "$init" = systemd ]; then
        fragment=$(systemctl show -p FragmentPath "$unit") || preserve "Cannot query systemd"
        expected=
        if [ -e "$service" ]; then expected=$service; fi
        [ "$fragment" = "FragmentPath=$expected" ] || preserve "Service managed elsewhere"
        drops=$(systemctl show -p DropInPaths "$unit") || preserve "Cannot query systemd overrides"
        if [ -n "$expected" ]; then
            [ "$(systemctl show -p NeedDaemonReload "$unit")" = NeedDaemonReload=no ] ||
                preserve "Service definition changed on disk"
        fi
        if [ "$drops" != DropInPaths= ]; then
            check_overrides "${drops#DropInPaths=}"
        fi
    else
        [ ! -e /etc/conf.d/xboard-node ] && [ ! -e /etc/systemd/system/xboard-node.service ] ||
            preserve "External service definition"
        for registration in /etc/runlevels/*/xboard-node; do
            if [ -L "$registration" ] || [ -e "$registration" ]; then
                [ "$registration" = /etc/runlevels/default/xboard-node ] && enabled || preserve "Unexpected OpenRC registration"
            fi
        done
    fi
    if [ ! -f "$service" ]; then
        [ ! -e "$node" ] && [ ! -e "$cli" ] && [ ! -L "$link" ] && [ ! -e "$link" ] && [ ! -e "$self" ] &&
            [ ! -e "$root/install-meta.json" ] || preserve "Conflicting or partial installation"
        if [ -e "$conf" ] || [ -e "$root/credentials.env" ]; then
            [ -s "$conf" ] && [ -s "$root/credentials.env" ] || preserve "Incomplete retained configuration"
            kind=retained
        fi
        return 0
    fi
    [ -x "$cli" ] && [ -x "$node" ] && [ -L "$link" ] && [ "$link" -ef "$cli" ] && [ -s "$conf" ] &&
        { [ -s "$root/credentials.env" ] || [ "$action" = uninstall ]; } || preserve "Incomplete installation"
    node_sha=$(digest "$node")
    cli_sha=$(digest "$cli")
    copy_sha=none
    if [ -f "$self" ]; then copy_sha=$(digest "$self"); fi
    case $node_sha:$cli_sha in
        acd9d96c1de50b12c435cb16edb1f9e8666b0aa17060598184ae30c81ae21d60:8a8d1ab472e7ec3738c29ca709f2432f3b778ee0520c2bd8ee9032e625ce06c7)
            if [ "$0" != "$self" ]; then
                actual=$(printf '%s\n' "$qmm_program" | sha256sum)
                # Earlier rc3 installers shipped the same binaries.
                case "$copy_sha" in
                    "${actual%% *}") ;;
                    none) refresh=missing ;;
                    aded57386070b3cf29c92110a660870e91cbbf52def2513ecb93bd5f16a09612|\
                    a21564ff2e4651d00073183aa116596cb2a2114f3044e9af5f8849561128938b|\
                    226ebcd535a92b0327f1bc7d0bc761caad4f04640257808840979020dbe9441c) refresh=outdated ;;
                    *) preserve "Installed script differs" ;;
                esac
            fi
            if [ "$copy_sha" = none ]; then
                case "$action:$refresh" in
                    check:missing|upgrade:missing) ;;
                    *) preserve "Missing installed script. Run upgrade from the public installer" ;;
                esac
            fi
            kind=current ;;
        # Published QMM rc2 pair with its installed script.
        f68f66c766add00589d3460b7b21e0811b5557ea0d1c06d6a0f7e8e4d16f3b0f:a744af46749b38977b234db94f574ea4201b895bb2828f209d5bd6c13ebde931)
            [ "$copy_sha" = 4fa84ac82a5fdb96fd90298e5f5544d54fc600479e77a2d3c271b66538096a33 ] || preserve "Installed rc2 script differs"
            kind=previous ;;
        # Published QMM rc1 pair with its installed script.
        dddea3be92cad27272ad0fa0c95e11ebd6f629e10eb63bd1c18d2b48fc4b0d6c:6873080e8126881ce97142121189603e33fc6b0a2c7f1497c1cdd11ed48e0fb1)
            [ "$copy_sha" = 059cdf244ec7ca1c624edf302e659de9f791ae5ddfb7812198fddebebc3e1e59 ] || preserve "Installed rc1 script differs"
            kind=previous ;;
        # Official upstream v1.13 release pair and fixed-source v1.13 build pair.
        55bf71fa9d9f2048d3255ae7c0af929a41897ca7743f6ead34132a6ca4c79043:8ec7b9bbf0abb99a9c24b1b3ceef1ed5496f458e7dc22b09c33b098d5b2aad9e|\
        2a9ead07aec4db99e4b8ecfbc90dca75d6bb8a4db5753fc82f2c804226d156c0:74b47cbf6dcff71e9eef9dac6e94b7ae6fcc6612568bbbdcbba03aa7d19985cf)
            [ "$copy_sha" = none ] || [ "$copy_sha" = 5473e11af436e0aa3651dd5d465dbdf52eedaf5a1ec6ef90ca3c74016ef26423 ] || preserve "Unknown stock installer"
            kind=stock ;;
        *) preserve "Unknown, modified or newer node/manager pair" ;;
    esac
    if [ "$init" = openrc ]; then
        { [ "$kind" = current ] || [ "$kind" = previous ]; } && [ "$(cat "$service")" = "$(unit_text)" ] || preserve "Unknown OpenRC service"
    else
        unit_sha=$(while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in ''|'#'*) continue ;; esac
            printf '%s\n' "$line"
        done <"$service" | sha256sum)
        case ${unit_sha%% *} in d5dcf2e8b5301e7ef6259b0994f5c20b73aff605e0b302ff72a849aed1ef9521|b38417d20cb421cf06fa0adde9f68b3fb3cf5ae458b00abfddbdb2bf09412242|44f2069ca42a0db917f0159879bdc83c0384e24e97f2846e1ecfd7bfa8d66890) ;; *) preserve "Unrecognized unit file" ;; esac
    fi
}

usage() {
    cat <<'HELP'
Xboard-Node-QMM for Linux amd64 / systemd or Alpine OpenRC
  check (default, read-only) | [install] [--mode machine|node] --panel URL --token TOKEN (--machine-id ID | --node-id ID)
  upgrade [--version latest|1.0-rc3] [--no-rollback] | status | uninstall [--purge] [--yes] | help
  -a/--api --panel, -t --token (or XBOARD_INSTALL_TOKEN), -n --node-id
  Use sh from a root shell. HTTPS downloads use curl or supported wget.
  Prefer XBOARD_INSTALL_TOKEN_FILE (root-owned, mode 0600) when no --token is supplied.
  -T/--node-type TYPE, -k/--kernel singbox|xray, --health-port PORT (0 disables)
  --gomemlimit SIZE, --gogc N, --binary PATH, --xbctl-binary PATH
  Existing target keeps its settings and credentials unless --force-reconfigure.
  Use xbctl bind to add targets. Purge deletes all local data including accounting.
HELP
}

parse() {
    if [ "$#" -eq 0 ]; then action=check; return; fi
    while [ "$#" -gt 0 ]; do
        case $1 in
            install|upgrade|uninstall|status|help|check)
                [ -z "$action" ] || fail "Only one action is allowed"
                action=$1 ;;
            --help|-h) usage; exit 0 ;;
            --mode) mode=${2:?}; shift ;;
            --panel|-a|--api) panel=${2:?}; shift ;;
            --token|-t) token=${2:?}; shift ;;
            --machine-id) machine=${2:?}; shift ;;
            --node-id|-n) id=${2:?}; shift ;;
            --node-type|-T) node_type=${2:?}; shift ;;
            --kernel|-k) kernel=${2:?}; shift ;;
            --version) version=${2:?}; shift ;;
            --health-port) port=${2:?}; shift ;;
            --gomemlimit) memlimit=${2:?}; shift ;;
            --gogc) gogc=${2:?}; shift ;;
            --binary) local_node=${2:?}; shift ;;
            --xbctl-binary) local_cli=${2:?}; shift ;;
            --force-reconfigure) force=1 ;;
            --purge) purge=1 ;;
            --no-rollback) no_rollback=1 ;;
            --yes|-y) yes=1 ;;
            *) fail "Unknown option. See --help" ;;
        esac
        shift
    done
    action=${action:-install}
}

download() {
    case $fetch_tool in
        curl) curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 \
                  --max-time 300 --retry 2 -o "$2" "$1" ;;
        wget) wget -q -T 60 -O "$2" "$1" ;;
        *) fail "No HTTPS downloader selected" ;;
    esac || fail "HTTPS download failed. Check network, system CA trust and release files"
}
stage_binary() {
    pending=$stage/$1.pending
    if [ -n "$2" ]; then cp -- "$2" "$pending"; else download "$assets/$1-linux-amd64" "$pending"; fi
    [ "$(digest "$pending")" = "$3" ] || fail "Invalid $1 digest. Get both files from the matching release"
    chmod 755 "$pending"
    mv -fT "$pending" "$stage/$1"
}
validate_request() {
    if [ -n "${XBOARD_INSTALL_TOKEN_FILE:-}" ] && [ -z "$token" ]; then
        file=$XBOARD_INSTALL_TOKEN_FILE
        [ -f "$file" ] && [ ! -L "$file" ] && [ "$(stat -c %u:%a "$file")" = 0:600 ] || fail "Use a root-owned 0600 token file"
        token=$(cat "$file")
    fi
    if [ -n "$machine" ] && [ -z "$id" ] && [ "${mode:-machine}" = machine ]; then
        mode=machine; target_id=$machine
    elif [ -n "$id" ] && [ -z "$machine" ] && [ "${mode:-node}" = node ]; then
        mode=node; target_id=$id
    else fail "Supply one ID matching the mode"; fi
    case $target_id in 0*|*[!0-9]*) fail "Invalid ID" ;; esac
    case $panel in *[[:space:]]*) fail "Invalid panel" ;; http://?*|https://?*) ;; *) fail "Invalid panel" ;; esac
    case $token in ''|*'
'*|*"$(printf '\r')"*) fail "A single-line token is required" ;; esac
    case $port in ''|*[!0-9]*|??????*) fail "Invalid health port" ;; esac
    [ "$port" -le 65535 ] || fail "Invalid health port"
    case $kernel in [Ss][Ii][Nn][Gg][Bb][Oo][Xx]) kernel=singbox ;; [Xx][Rr][Aa][Yy]) kernel=xray ;; *) fail "Invalid kernel" ;; esac
}
prepare_config() {
    set -- --mode "$mode" "--$mode-id" "$target_id" --panel "$panel"
    if [ -f "$conf" ]; then
        set -- "$@" --config "$conf"
        target=$("$probe" config has-target "$@")
        if [ "$force" = 0 ]; then
            [ "$target" = present ] || fail "Different target. Use xbctl bind or explicitly reconfigure"
            echo "Keeping existing configuration and credentials (supplied token ignored)"
            return 0
        fi
        set -- "$@" --credentials-in "$root/credentials.env"
    fi
    [ -z "$node_type" ] || set -- "$@" --node-type "$node_type"
    [ -z "$memlimit" ] || set -- "$@" --gomemlimit "$memlimit"
    [ -z "$gogc" ] || set -- "$@" --gogc "$gogc"
    XBOARD_INSTALL_TOKEN=$token "$probe" config init "$@" --kernel "$kernel" --health-port "$port" --version "$release" \
        --install-root "$root" --output "$stage/config.yml" --credentials-out "$stage/credentials.env" \
        --meta "$stage/install-meta.json" >/dev/null
    files="$files $conf $root/credentials.env $root/install-meta.json"
}
prepare_service() {
    if [ ! -f "$service" ]; then
        unit_text >"$stage/$unit"
        if [ "$init" = openrc ]; then chmod 755 "$stage/$unit"; else chmod 644 "$stage/$unit"; fi
        files="$files $service"
    fi
    ln -s "$cli" "$stage/link"
    probe=$stage/probe
    ln "$stage/xbctl" "$probe"
    stage_installer
}
stage_installer() {
    if [ "$0" = "$self" ]; then cp "$self" "$stage/install.sh"
    else printf '%s\n' "$qmm_program" >"$stage/install.sh"; fi
    chmod 700 "$stage/install.sh"
}

healthy() {
    attempt=0
    while [ "$attempt" -lt 30 ]; do
        attempt=$((attempt+1))
        sleep 1
        active || return 1
        if [ "$port" = 0 ] || [ "$("$1" health 2>/dev/null)" = ok ]; then
            running_node || return 1
            return 0
        fi
    done
    return 1
}
key() {
    case $1 in "$link") echo link ;; "$service") echo "$unit" ;; *) echo "${1##*/}" ;; esac
}
snapshot() {
    mkdir -p "$root/backups"
    backup=$(mktemp -d "$root/backups/qmm.XXXXXXXX")
    # Only fixed paths declared in this script are permitted in files.
    for path in $files; do
        if [ -e "$path" ] || [ -L "$path" ]; then cp -a "$path" "$backup/$(key "$path")"; fi
    done
    printf 'active=%d enabled=%d\n' "$replacing" "$replacing" >"$backup/state"
}
replace_file() {
    # Create a sibling on the target filesystem. A failed copy never removes the old file.
    work=$(mktemp -d "${2%/*}/.qmm.XXXXXXXX") || return 1
    if cp -a "$1" "$work/next" && mv -fT "$work/next" "$2"; then
        rm -rf -- "$work"
    else
        rm -rf -- "$work"
        return 1
    fi
}
restore() {
    bad=0
    if [ -f "$service" ]; then
        if [ "$init" = systemd ] || active; then manage stop || bad=1; fi
        if [ "$replacing" = 0 ]; then manage disable || bad=1; fi
    fi
    for path in $files; do
        old=$backup/$(key "$path")
        if [ -e "$old" ] || [ -L "$old" ]; then replace_file "$old" "$path" || bad=1
        else rm -f -- "$path" || bad=1; fi
    done
    if [ "$replacing" = 0 ]; then reload_units || bad=1
    else
        manage start || bad=1
        port=$old_port
        healthy "$probe" || bad=1
    fi
    if [ "$bad" = 1 ]; then echo "Recovery incomplete. Check $backup" >&2
    else echo "Previous installation restored ($kind)" >&2; fi
}
finish() {
    rc=$?
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    if [ "$armed" = 1 ]; then restore; fi
    if [ -n "$stage" ]; then rm -rf -- "$stage"; fi
    exit "$rc"
}
uninstall() {
    if [ "$yes" = 0 ]; then
        printf 'Uninstall? --purge also deletes accounting. [y/N] ' >/dev/tty
        read -r answer </dev/tty
        case $answer in y|Y) ;; *) exit 0 ;; esac
    fi
    if active; then manage stop; fi
    if enabled; then manage disable; fi
    rm -f "$service"
    reload_units
    rm -f "$node" "$cli" "$link" "$self" "$root/install-meta.json"
    if [ "$purge" = 1 ]; then rm -rf -- "$root"; fi
}

main() {
    parse "$@"
    [ "$no_rollback" = 0 ] || [ "$action" = upgrade ] || fail "Use --no-rollback only with upgrade"
    case $action in
        help) usage; return ;;
        status)
            echo "Installer: QMM $release"
            if [ ! -e "$cli" ]; then echo "Not installed"; return; fi
            require_commands sha256sum
            [ ! -L "$cli" ] && [ "$(digest "$cli")" = 8a8d1ab472e7ec3738c29ca709f2432f3b778ee0520c2bd8ee9032e625ce06c7 ] || preserve "Unrecognized installed manager"
            read_platform
            "$cli" status
            if [ "$(digest "$node")" = acd9d96c1de50b12c435cb16edb1f9e8666b0aa17060598184ae30c81ae21d60 ] && running_node; then echo "Running QMM $release"; else echo "Running version unverified"; return 1; fi
            return ;;
    esac
    [ "$version" = latest ] || [ "$version" = "$release" ] || fail "Unsupported QMM version. Use the matching installer"
    require_commands id
    [ "$(id -u)" = 0 ] || fail "Run from a root shell (su -). sudo is not required"
    require_commands flock rm stat sha256sum cat
    read_platform
    if [ "$action" = install ]; then validate_request
    elif [ "$force" = 1 ]; then fail "Use --force-reconfigure only with install"; fi
    inspect
    if [ "$action" = check ]; then
        echo "Installation: $kind"
        if [ "$kind" != current ]; then
            require_commands mktemp cp mv chmod ln mkdir sleep
            if [ -z "$local_node" ] || [ -z "$local_cli" ]; then need_download; fi
        fi
        case $kind in fresh|retained) ;; *) check_intent ;; esac
        if [ "$kind" = current ]; then
            "$cli" health
            if [ -n "$refresh" ]; then
                require_commands mktemp chmod mv
                echo "Local installer $refresh. Run upgrade from the public installer to refresh it"
            fi
        fi
        return 0
    fi
    if [ "$action" = upgrade ] && [ "$version" = latest ] && [ -z "$local_node$local_cli" ] && [ "$0" = "$self" ]; then
        check_intent
        require_commands mktemp
        need_download
        stage=$(mktemp -d)
        trap finish EXIT
        download "$entry" "$stage/entry"
        { read -r first; read -r marker; } <"$stage/entry"
        [ "$marker" = '# Xboard-Node-QMM installer' ] || fail "Unexpected installer"
        /bin/sh -n "$stage/entry"
        /bin/sh "$stage/entry" "$@"
        return 0
    fi
    exec 9>>/run/xboard-node-install.lock
    flock -n 9 || fail "Installer busy. Retry after the current operation"
    inspect
    if [ "$action" = uninstall ]; then
        [ "$kind" = current ] || preserve "No verified QMM installation to remove"
        uninstall
        return 0
    fi
    case $kind in
        fresh|retained) [ "$action" = install ] || preserve "Missing installed service" ;;
        *) check_intent ;;
    esac
    if [ "$kind" = current ]; then
        [ -z "$local_node" ] || [ "$(digest "$local_node")" = acd9d96c1de50b12c435cb16edb1f9e8666b0aa17060598184ae30c81ae21d60 ] || preserve "Local node mismatch"
        [ -z "$local_cli" ] || [ "$(digest "$local_cli")" = 8a8d1ab472e7ec3738c29ca709f2432f3b778ee0520c2bd8ee9032e625ce06c7 ] || preserve "Local manager mismatch"
        if [ "$force" = 0 ]; then
            probe=$cli
            if [ "$action" = install ]; then prepare_config; fi
            "$cli" health || preserve "Service health check failed"
            if [ "$action" = upgrade ] && [ -n "$refresh" ]; then
                # Only the installer changes. Stage on the same filesystem for atomic replacement.
                require_commands mktemp chmod mv
                stage=$(mktemp -d "$root/.qmm.XXXXXXXX")
                trap finish EXIT
                trap 'exit 130' INT TERM HUP
                stage_installer
                prior=$copy_sha
                inspect
                [ "$kind" = current ] && [ "$copy_sha" = "$prior" ] &&
                    [ "$(digest "$stage/install.sh")" = "${actual%% *}" ] || preserve "Installation changed during staging"
                check_intent
                mv -fT "$stage/install.sh" "$self"
                echo "Local installer refreshed without restarting the service"
            fi
            echo "Xboard-Node-QMM $release already installed and healthy"
            return 0
        fi
    fi
    require_commands mktemp cp mv mkdir sleep
    if [ "$kind" != current ]; then
        require_commands chmod ln
        if [ -z "$local_node" ] || [ -z "$local_cli" ]; then need_download; fi
    fi
    mkdir -p /usr/local/bin
    stage=$(mktemp -d /usr/local/bin/.qmm.XXXXXXXX)
    trap finish EXIT
    trap 'exit 130' INT TERM HUP
    probe=$cli
    if [ "$kind" != current ]; then
        echo "Release candidate. Sources and notices: xboard-node-source.tar.gz (MPL-2.0, GPL-3)"
        stage_binary xboard-node "$local_node" 'acd9d96c1de50b12c435cb16edb1f9e8666b0aa17060598184ae30c81ae21d60'
        stage_binary xbctl "$local_cli" '8a8d1ab472e7ec3738c29ca709f2432f3b778ee0520c2bd8ee9032e625ce06c7'
        "$stage/xboard-node" -v
        "$stage/xbctl" version
        files="$node $cli $link $self"
        prepare_service
    fi
    old_port=0
    if [ -f "$conf" ]; then old_port=$("$probe" config health-port --config "$conf"); fi
    if [ "$action" = install ]; then prepare_config; fi
    unset token
    port=$old_port
    if [ -f "$stage/config.yml" ]; then port=$("$probe" config health-port --config "$stage/config.yml"); fi
    mkdir -p "$root"
    before=$kind
    inspect
    [ "$kind" = "$before" ] || preserve "Installation changed during staging"
    if [ -f "$service" ]; then check_intent; replacing=1; fi
    if [ "$no_rollback" = 0 ]; then
        snapshot
        armed=1
    else
        echo "Upgrade without backup or automatic rollback"
    fi
    if [ "$replacing" = 1 ]; then manage stop; fi
    for path in $files; do
        case $path in
            "$node"|"$cli") mv -fT "$stage/${path##*/}" "$path" ;;
            *) replace_file "$stage/$(key "$path")" "$path" ;;
        esac
    done
    if [ "$replacing" = 0 ]; then reload_units; manage enable; fi
    manage start
    enabled || fail "Autostart verification failed"
    healthy "$cli" || fail "Startup check failed"
    armed=0
    echo "Xboard-Node-QMM $release installed.${backup:+ Backup: $backup}"
}
main "$@"

QMM_PROGRAM
)
    . /proc/self/fd/0 <<QMM_EXEC
$qmm_program
QMM_EXEC
}
run_entry "$@"
