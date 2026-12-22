#!/usr/bin/env bash
# Re-run under bash if started with `sh script`.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
#
# tljh-egress - Stop this server opening connections into the campus network.
# (Source: scripts/tljh_egress.sh in the setup repo; tljh_server_setup.sh
# installs it to /usr/local/sbin.)
#
# Usage:
#   sudo tljh-egress check                   test the settings, change nothing
#   sudo tljh-egress log                     log what would be blocked, block nothing
#   sudo tljh-egress report [since]          summarize the log (default "7 days ago")
#   sudo tljh-egress enforce [minutes]       block, on trial: goes back to log-only
#                                            after 10 minutes unless confirmed
#   sudo tljh-egress confirm                 keep blocking, also after a reboot
#   sudo tljh-egress reload                  re-read the settings after an edit
#   sudo tljh-egress off                     remove the rules, also after a reboot
#   sudo tljh-egress status                  current mode, rules and counters
#   sudo tljh-egress allow-ssh <who> [address [port]]
#                                            let <who> SSH into campus, or only
#                                            to one address (port 22 if not given)
#   sudo tljh-egress remove-ssh <who>        remove every SSH line for <who>
#
#   <who> is a Linux account (jupyter-<name>) or a Linux group (@<group>).
#   Group members are looked up when the rules load, so run `reload` after
#   adding or removing members.
#
# Settings: /etc/tljh-egress.conf (campus address ranges, needed services and
# the SSH accounts). Real addresses belong there, not in the repo.
#
# What is blocked: NEW connections from this server to the "block" ranges, on
# every port, for every account including root. What still works: replies to
# connections opened from outside (the reverse proxy, admins' SSH logins),
# traffic within this server, the internet, and the "allow" and "ssh" lines.
#
# The rules live in their own nftables table (inet tljh_egress), so ufw and
# other firewall rules are left alone. A connection has to pass both.
#
# Limits: anyone with root (hub admins have sudo) can turn this off. A
# connection that is already open when blocking starts stays open until it ends.

set -euo pipefail
trap 'echo "error: failed at line $LINENO: $BASH_COMMAND" >&2' ERR
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

CONF=/etc/tljh-egress.conf
STATE_DIR=/var/lib/tljh-egress
MODE_FILE=$STATE_DIR/mode           # mode used at boot: off, log or enforce
TABLE=tljh_egress
LOG_PREFIX="tljh-egress: "
ROLLBACK_UNIT=tljh-egress-rollback

usage() { sed -n '5,/^$/s/^# \{0,1\}//p' "$0"; }
die()   { echo "error: $*" >&2; exit 1; }
warn()  { echo "warning: $*" >&2; }
join()  { local IFS=,; echo "$*"; }

# --- Settings -----------------------------------------------------------------

BLOCK4=() BLOCK6=() ALLOW_RULES=() SSH_RULES=() SSH_WHO=()

ADDR_RE='^[0-9a-fA-F:.]+(/[0-9]+)?$'
PORT_RE='^[0-9]+(-[0-9]+)?$'
WHO_RE='^@?[a-z_][a-z0-9_.-]*$'

family_of() { if [[ "$1" == *:* ]]; then echo ip6; else echo ip; fi; }

# uids_of <account|@group>: user IDs separated by commas; empty if none.
uids_of() {
    local members m uid
    local -a uids=()
    if [[ "$1" == @* ]]; then
        members=$(getent group "${1#@}" | cut -d: -f4) || true
    else
        members=$1
    fi
    for m in ${members//,/ }; do
        if uid=$(id -u -- "$m" 2>/dev/null); then uids+=("$uid"); fi
    done
    join "${uids[@]}"
}

read_conf() {
    local line n=0 word addr proto port extra uids dest
    [[ -f "$CONF" ]] || die "missing $CONF (copy config/tljh_egress.conf.example from the setup repo)"
    BLOCK4=() BLOCK6=() ALLOW_RULES=() SSH_RULES=() SSH_WHO=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line=${line%%#*}
        read -r word addr proto port extra <<<"$line" || true
        [[ -n "$word" ]] || continue
        case "$word" in
            block|allow)
                [[ "$addr" =~ $ADDR_RE ]] || die "$CONF line $n: '$addr' is not an IP address or range" ;;
        esac
        case "$word" in
            block)
                [[ -z "$proto" ]] || die "$CONF line $n: expected: block <range>"
                if [[ $(family_of "$addr") == ip6 ]]; then BLOCK6+=("$addr"); else BLOCK4+=("$addr"); fi ;;
            allow)
                [[ "$proto" =~ ^(tcp|udp)$ && "$port" =~ $PORT_RE && -z "$extra" ]] \
                    || die "$CONF line $n: expected: allow <address> tcp|udp <port>"
                ALLOW_RULES+=("$(family_of "$addr") daddr $addr $proto dport $port accept") ;;
            ssh)
                # Here the words are: ssh <who> [address [port]]
                [[ "$addr" =~ $WHO_RE && ( -z "$proto" || "$proto" =~ $ADDR_RE ) \
                    && ( -z "$port" || "$port" =~ $PORT_RE ) && -z "$extra" ]] \
                    || die "$CONF line $n: expected: ssh <account or @group> [address [port]]"
                # A deleted account must not stop the rules loading at boot.
                uids=$(uids_of "$addr")
                if [[ -z "$uids" ]]; then
                    warn "$CONF line $n: no account '$addr', or an empty group; skipped"
                    continue
                fi
                dest=""
                [[ -z "$proto" ]] || dest="$(family_of "$proto") daddr $proto "
                SSH_RULES+=("meta skuid { $uids } ${dest}tcp dport ${port:-22} accept")
                SSH_WHO+=("$addr -> ${proto:-anywhere} port ${port:-22}") ;;
            *) die "$CONF line $n: unknown word '$word' (use block, allow or ssh)" ;;
        esac
    done < "$CONF"
    [[ ${#BLOCK4[@]} -gt 0 || ${#BLOCK6[@]} -gt 0 ]] || die "$CONF has no 'block' lines"
}

# Ranges that are never public. Without a public range in the settings, campus
# machines that have public addresses would stay reachable.
warn_if_only_private() {
    local r
    for r in "${BLOCK4[@]}"; do
        [[ "$r" =~ ^(10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]] || return 0
    done
    warn "only private ranges are blocked. Add the campus's public range(s) to $CONF."
}

# --- Rules --------------------------------------------------------------------

# ruleset <log|enforce>: print the rules. The first two lines make loading them
# a replacement in one step, with no moment without rules.
ruleset() {
    local r
    echo "add table inet $TABLE"
    echo "delete table inet $TABLE"
    echo "table inet $TABLE {"
    echo "  chain output {"
    echo "    type filter hook output priority filter; policy accept;"
    echo "    oifname \"lo\" accept"
    echo "    ct state established,related accept"
    # Basics the network itself needs: DHCP, and IPv6 neighbour discovery.
    echo "    udp sport 68 udp dport 67 accept"
    echo "    udp sport 546 udp dport 547 accept"
    echo "    icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert, mld-listener-report, mld2-listener-report } accept"
    for r in "${ALLOW_RULES[@]}" "${SSH_RULES[@]}"; do echo "    $r"; done
    if [[ ${#BLOCK4[@]} -gt 0 ]]; then echo "    ip daddr @campus4 goto refuse"; fi
    if [[ ${#BLOCK6[@]} -gt 0 ]]; then echo "    ip6 daddr @campus6 goto refuse"; fi
    echo "  }"
    if [[ ${#BLOCK4[@]} -gt 0 ]]; then
        echo "  set campus4 { type ipv4_addr; flags interval; auto-merge; elements = { $(join "${BLOCK4[@]}") } }"
    fi
    if [[ ${#BLOCK6[@]} -gt 0 ]]; then
        echo "  set campus6 { type ipv6_addr; flags interval; auto-merge; elements = { $(join "${BLOCK6[@]}") } }"
    fi
    echo "  chain refuse {"
    echo "    limit rate 60/minute burst 60 packets log prefix \"$LOG_PREFIX\" flags skuid"
    if [[ $1 == enforce ]]; then
        echo "    counter reject with icmpx admin-prohibited"
    else
        echo "    counter accept"
    fi
    echo "  }"
    echo "}"
}

load()  { read_conf; ruleset "$1" | nft -f -; }

live_mode() {
    local rules
    rules=$(nft list chain inet "$TABLE" refuse 2>/dev/null) || { echo off; return; }
    if [[ "$rules" == *reject* ]]; then echo enforce; else echo log; fi
}

saved_mode() { cat "$MODE_FILE" 2>/dev/null || echo off; }
save_mode()  { install -d -m 0755 "$STATE_DIR"; echo "$1" > "$MODE_FILE"; }

rollback_pending() { systemctl is-active --quiet "$ROLLBACK_UNIT.timer"; }
cancel_rollback()  { systemctl stop "$ROLLBACK_UNIT.timer" 2>/dev/null || true; }

# reapply: load the settings again in whichever mode is running.
reapply() {
    local mode
    mode=$(live_mode)
    if [[ $mode == off ]]; then
        echo "The rules are off, so this applies when you next turn them on."
    else
        load "$mode"
        echo "Applied (mode: $mode)."
    fi
}

# --- Commands -----------------------------------------------------------------

[[ $# -gt 0 ]] || { usage; exit 1; }
CMD=$1; shift
case "$CMD" in -h|--help|help) usage; exit 0 ;; esac
[[ $EUID -eq 0 ]] || die "run with sudo"
command -v nft >/dev/null || die "nft not found; install it with: sudo apt-get install nftables"

case "$CMD" in
    check)
        read_conf
        ruleset enforce | nft -c -f -
        warn_if_only_private
        echo "Settings OK."
        echo "  blocked ranges  : ${BLOCK4[*]} ${BLOCK6[*]}"
        echo "  allowed services: ${#ALLOW_RULES[@]}"
        echo "  SSH exceptions  : ${#SSH_WHO[@]}"
        for who in "${SSH_WHO[@]}"; do echo "    $who"; done
        ;;
    log)
        load log
        cancel_rollback
        save_mode log
        warn_if_only_private
        echo "Log-only: nothing is blocked. See what would be with: sudo tljh-egress report"
        ;;
    report)
        # One line per account, destination and port, most frequent first.
        # Logging is limited to 60 lines a minute, so counts can be low.
        journalctl -k -o cat --no-pager --since "${1:-7 days ago}" \
        | awk -v p="$LOG_PREFIX" 'index($0, p) {
                uid = dst = proto = port = "-"
                for (i = 1; i <= NF; i++) {
                    split($i, kv, "=")
                    if (kv[1] == "UID") uid = kv[2]
                    if (kv[1] == "DST" && dst == "-") dst = kv[2]
                    if (kv[1] == "PROTO" && proto == "-") proto = kv[2]
                    if (kv[1] == "DPT" && port == "-") port = kv[2]
                }
                n[uid " " dst " " proto " " port]++
            } END { for (k in n) print n[k], k }' \
        | sort -rn \
        | { printf '%7s  %-24s %-39s %-6s %s\n' COUNT ACCOUNT DESTINATION PROTO PORT
            while read -r count uid dst proto port; do
                name=$uid
                [[ $uid == - ]] || name=$(getent passwd "$uid" | cut -d: -f1) || name=$uid
                printf '%7s  %-24s %-39s %-6s %s\n' "$count" "${name:-$uid}" "$dst" "$proto" "$port"
            done; }
        ;;
    enforce)
        minutes=${1:-10}
        [[ "$minutes" =~ ^[1-9][0-9]*$ ]] || die "minutes must be a whole number"
        # Log mode also makes the kernel start tracking connections. Blocking
        # without it could cut off the SSH session you are typing in.
        [[ $(live_mode) != off ]] || die "run 'sudo tljh-egress log' first, and look at the report"
        read_conf
        ruleset enforce | nft -c -f -
        warn_if_only_private
        # The timer starts before the block does, so a lockout undoes itself.
        cancel_rollback
        systemd-run --quiet --collect --unit="$ROLLBACK_UNIT" --on-active="${minutes}min" \
            --timer-property=AccuracySec=1s "$(readlink -f "$0")" log
        load enforce
        echo "Blocking for $minutes minutes, then back to log-only."
        echo "Open a NEW SSH session and load the hub through the proxy. If both work:"
        echo "  sudo tljh-egress confirm"
        ;;
    confirm)
        [[ $(live_mode) == enforce ]] || die "not blocking now; run 'sudo tljh-egress enforce' first"
        cancel_rollback
        # In case the timer fired between the check above and its cancellation.
        load enforce
        save_mode enforce
        echo "Blocking is on, and stays on after a reboot."
        ;;
    reload)
        reapply
        ;;
    boot)                               # used by tljh-egress.service
        mode=$(saved_mode)
        case "$mode" in
            off) echo "mode is off; no rules loaded" ;;
            log|enforce) load "$mode"; echo "rules loaded (mode: $mode)" ;;
            *) die "unexpected mode '$mode' in $MODE_FILE" ;;
        esac
        ;;
    off)
        cancel_rollback
        save_mode off
        nft delete table inet "$TABLE" 2>/dev/null || true
        echo "The rules are off."
        ;;
    status)
        echo "Now     : $(live_mode)"
        echo "At boot : $(saved_mode)"
        if rollback_pending; then
            echo "On trial: goes back to log-only unless you run 'sudo tljh-egress confirm'"
        fi
        nft list table inet "$TABLE" 2>/dev/null || true
        ;;
    allow-ssh|remove-ssh)
        if [[ $CMD == allow-ssh ]]; then
            [[ $# -ge 1 && $# -le 3 ]] || die "expected: allow-ssh <account or @group> [address [port]]"
            [[ -z "${2:-}" || "$2" =~ $ADDR_RE ]] || die "'$2' is not an IP address or range"
            [[ -z "${3:-}" || "$3" =~ $PORT_RE ]] || die "'$3' is not a port"
        else
            [[ $# -eq 1 ]] || die "expected: remove-ssh <account or @group>"
        fi
        who=$1
        [[ "$who" =~ $WHO_RE ]] || die "invalid account or group name '$who'"
        [[ -f "$CONF" ]] || die "missing $CONF"
        if [[ $CMD == allow-ssh ]]; then
            [[ -n "$(uids_of "$who")" ]] \
                || die "no account '$who', or an empty group. Hub accounts are named jupyter-<name> and exist after the first login."
            entry="ssh $*"
            if grep -Fxq -- "$entry" "$CONF"; then
                echo "'$entry' is already in $CONF."
            else
                # A bad line would stop the rules loading at the next boot, so
                # take it out again if nft refuses it.
                before=$(cat "$CONF")
                printf '%s\n%s\n' "$before" "$entry" > "$CONF"
                if ! (read_conf; ruleset enforce | nft -c -f -); then
                    printf '%s\n' "$before" > "$CONF"
                    die "'$entry' was not added; $CONF is unchanged"
                fi
                echo "Added '$entry' to $CONF."
            fi
        else
            # Escape dots, so the name matches only itself.
            pattern="^[[:space:]]*ssh[[:space:]]+${who//./\\.}([[:space:]#]|\$)"
            grep -Eq "$pattern" "$CONF" || die "$who is not on the list"
            sed -Ei "/$pattern/d" "$CONF"
            echo "$who is off the list. SSH sessions already open stay open."
        fi
        reapply
        ;;
    *) die "unknown command '$CMD' (see --help)" ;;
esac
