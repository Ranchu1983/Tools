#!/usr/bin/env bash
# ssh_lock.sh -- hold a Linux PC: while locked, sshd accepts only chosen keys and
# refuses every other new login (password included) with a banner. The lock lives
# under /run, so a reboot clears it, and it releases itself at its expiry.
#
# Generic version of polaris_automated_testing/scripts/rig_lock.sh plus the
# lease/renew loop of amon-gui-testing-framework/ssh_hold.py. See ssh_lock.md.
#
# On the target PC:
#   sudo ./ssh_lock.sh install [user]     one-time setup (drop-in, tmpfiles, sudoers)
#   sudo ./ssh_lock.sh uninstall          remove it all
#   ./ssh_lock.sh on [minutes] [reason] [extra keys]
#   ./ssh_lock.sh off
#   ./ssh_lock.sh status
#
# From a controller PC (agent forwarded, this file piped over ssh):
#   ./ssh_lock.sh remote <host[,host...]> <on|off|status> [minutes] [reason]
#   ./ssh_lock.sh hold   <host[,host...]> -- <command...>
#
# Environment (controller side):
#   SSH_LOCK_USER          ssh login user (default: ssh config / current user)
#   SSH_LOCK_LEASE         lease minutes for `hold` (default 30)
#   SSH_LOCK_REASON        text shown in the banner
#   SSH_LOCK_EXTRA_KEYS    file of break-glass authorized_keys lines
#
# Prints SSH_LOCK_STATE / SSH_LOCK_REASON, then SSH_LOCK_OK, or
# SSH_LOCK_FAILED: <reason> and exit 1.
set -uo pipefail

LOCK_DIR=/run/ssh-lock
LOCK_CONF="$LOCK_DIR/lock.conf"
LOCK_KEYS="$LOCK_DIR/authorized_keys"
LOCK_BANNER="$LOCK_DIR/banner"
LOCK_PID="$LOCK_DIR/expiry.pid"

DROPIN=/etc/ssh/sshd_config.d/99-ssh-lock.conf
TMPFILES=/etc/tmpfiles.d/ssh-lock.conf
SUDOERS=/etc/sudoers.d/ssh-lock

ACTION="${1:-status}"

fail() {
    echo "SSH_LOCK_FAILED: $1"
    exit 1
}

# --------------------------------------------------------------- target side

reload_sshd() {
    # Validate first: sshd exits on a reload with a broken config, and SSH is how
    # it would be repaired. Reload, not restart: a restart drops this session.
    # Retried: a lock whose reload is lost would stay in force with no timer.
    sudo -n /usr/sbin/sshd -t 2>/dev/null || return 1
    local i
    for i in 1 2 3; do
        sudo -n systemctl reload ssh 2>/dev/null || sudo -n systemctl reload sshd 2>/dev/null && return 0
        sleep 2
    done
    return 1
}

stop_expiry() {
    if [ -f "$LOCK_PID" ]; then
        # Kill the group: setsid made the timer shell a leader with a child `sleep`.
        # Only if that pid is still our timer: a stale file may name a reused pid.
        local pid
        pid=$(cat "$LOCK_PID")
        if [[ "$pid" =~ ^[0-9]+$ ]] && grep -qs "$LOCK_PID" "/proc/$pid/cmdline"; then
            kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null
        fi
        rm -f "$LOCK_PID"
    fi
}

# Writes stdin to $1 atomically, readable by sshd. Fails loudly: a lock with stale keys is worse than none.
put() {
    cat > "$1.tmp" && chmod 0644 "$1.tmp" && mv -f "$1.tmp" "$1" || fail "could not write $1"
}

# The effective sshd value of a keyword (lowercase), per `sshd -T`.
effective() {
    sudo -n /usr/sbin/sshd -T 2>/dev/null | awk -v k="$1" '$1==k {$1=""; sub(/^ /,""); print; exit}'
}

passwords() {
    local pw kbd
    pw=$(effective passwordauthentication)
    kbd=$(effective kbdinteractiveauthentication)
    if [ -z "$pw" ]; then
        echo "unknown"
    elif [ "$pw" = yes ] || [ "$kbd" = yes ]; then
        echo "offered"
    else
        echo "refused"
    fi
}

installed() {
    [ -d "$LOCK_DIR" ] && grep -rqs "$LOCK_DIR" /etc/ssh/sshd_config.d /etc/ssh/sshd_config \
        && echo yes || echo no
}

state() {
    local held="no" expires="-" reason="-" pw="-"
    if [ -f "$LOCK_CONF" ]; then
        held="yes"
        expires=$(sed -n 's/^# expires //p' "$LOCK_CONF" | head -1)
        reason=$(sed -n 's/^# reason //p' "$LOCK_CONF" | head -1)
        pw=$(passwords)
    fi
    echo "SSH_LOCK_STATE: host=$(hostname) installed=$(installed) held=$held expires=${expires:--} passwords=$pw"
    echo "SSH_LOCK_REASON: ${reason:--}"
}

do_install() {
    [ "$(id -u)" -eq 0 ] || fail "install needs root: sudo $0 install [user]"
    local user="${1:-${SUDO_USER:-}}"
    [ -n "$user" ] && id "$user" >/dev/null 2>&1 || fail "give the account that takes locks: sudo $0 install <user>"
    [ -d /etc/ssh/sshd_config.d ] || fail "/etc/ssh/sshd_config.d missing (OpenSSH < 8.2?)"
    grep -Eqs '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config \
        || fail "/etc/ssh/sshd_config has no 'Include /etc/ssh/sshd_config.d/*.conf'; add it at the top first"

    local systemctl sshd
    systemctl=$(command -v systemctl) || fail "systemctl not found"
    sshd=/usr/sbin/sshd
    [ -x "$sshd" ] || fail "$sshd not found"

    cat > "$DROPIN" <<EOF
# Installed by ssh_lock.sh. Does nothing while $LOCK_DIR is empty (every boot).
Include $LOCK_DIR/*.conf
EOF
    chmod 0644 "$DROPIN"

    cat > "$TMPFILES" <<EOF
# Installed by ssh_lock.sh. Recreated empty at every boot, so a reboot clears a lock.
d $LOCK_DIR 0755 $user $user -
EOF
    chmod 0644 "$TMPFILES"

    local tmp
    tmp=$(mktemp)
    cat > "$tmp" <<EOF
# Installed by ssh_lock.sh: the only privileged steps taking a lock needs.
$user ALL=(root) NOPASSWD: $sshd -t, $sshd -T, $systemctl reload ssh, $systemctl reload sshd
EOF
    visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; fail "generated sudoers line did not validate"; }
    install -o root -g root -m 0440 "$tmp" "$SUDOERS"
    rm -f "$tmp"

    systemd-tmpfiles --create "$TMPFILES" || fail "systemd-tmpfiles could not create $LOCK_DIR"
    "$sshd" -t || { rm -f "$DROPIN"; fail "sshd -t rejected the config; drop-in removed"; }
    "$systemctl" reload ssh 2>/dev/null || "$systemctl" reload sshd || fail "could not reload sshd"
    echo "installed for user '$user'. Keep this session open and test a fresh ssh login."
    state
}

do_uninstall() {
    [ "$(id -u)" -eq 0 ] || fail "uninstall needs root"
    stop_expiry
    rm -f "$DROPIN" "$TMPFILES" "$SUDOERS"
    rm -rf "$LOCK_DIR"
    /usr/sbin/sshd -t || fail "sshd -t fails after removal -- check /etc/ssh before reloading"
    systemctl reload ssh 2>/dev/null || systemctl reload sshd || fail "could not reload sshd"
    echo "uninstalled"
}

do_on() {
    local minutes="${1:-120}" reason="${2:-maintenance by $(id -un)}" extra="${3:-}"
    [[ "$minutes" =~ ^[1-9][0-9]*$ ]] || fail "minutes must be a positive integer, got '$minutes'"
    # One line only: a newline would turn the rest of the reason into sshd directives.
    reason=${reason//[[:cntrl:]]/ }
    [ -d "$LOCK_DIR" ] || fail "$LOCK_DIR does not exist: run 'sudo $0 install' on this PC"
    [ -w "$LOCK_DIR" ] || fail "$LOCK_DIR is not writable by $(id -un): install was done for another user"
    grep -rqs "$LOCK_DIR" /etc/ssh/sshd_config.d /etc/ssh/sshd_config \
        || fail "no sshd drop-in includes $LOCK_DIR, so a lock would do nothing: run install"
    sudo -n /usr/sbin/sshd -t 2>/dev/null && [ -n "$(effective port)" ] \
        || fail "cannot run 'sudo -n sshd -t/-T': sudoers entry missing or outdated, re-run install"

    # The keys that may come back in: the (forwarded) agent's, then the extras.
    local keys
    keys=$(ssh-add -L 2>/dev/null | grep -E '^(ssh|ecdsa|sk)-')
    [ -n "$keys" ] || fail "no keys in the SSH agent (SSH_AUTH_SOCK), so the lock would refuse you too; use ssh -A"
    extra=$(printf '%s\n' "$extra" | grep -vE '^[[:space:]]*(#|$)')
    [ -n "$extra" ] && keys="$keys"$'\n'"$extra"

    stop_expiry

    local expires token
    expires=$(date -d "+$minutes minutes" '+%FT%T') || fail "could not compute expiry"
    token="$(date +%s)-$$"

    put "$LOCK_KEYS" <<< "$keys"

    put "$LOCK_BANNER" <<EOF
This machine is held for $reason until $expires.

New SSH logins are refused until then. The lock releases itself at expiry and a
reboot clears it. If you need the machine now, ask whoever took the lock.
EOF

    # Written last: the included file is the one that takes effect.
    put "$LOCK_CONF" <<EOF
# ssh_lock.sh -- cleared by 'off', its expiry, or a reboot.
# expires $expires
# reason $reason
# token $token
AuthorizedKeysFile $LOCK_KEYS
PasswordAuthentication no
KbdInteractiveAuthentication no
Banner $LOCK_BANNER
EOF

    reload_sshd || { rm -f "$LOCK_CONF"; fail "sshd would not validate/reload, so the lock was removed"; }

    # Detached expiry timer; the token check stops a stale timer removing a newer lock.
    setsid nohup sh -c "echo \$\$ > '$LOCK_PID'; sleep $((minutes * 60)); \
        grep -qs '^# token $token\$' '$LOCK_CONF' || exit 0; \
        rm -f '$LOCK_CONF' '$LOCK_PID'; \
        for i in 1 2 3; do sudo -n systemctl reload ssh 2>/dev/null || sudo -n systemctl reload sshd 2>/dev/null && break; sleep 5; done" \
        >/dev/null 2>&1 < /dev/null &
    disown 2>/dev/null

    # sshd keeps the FIRST value it reads: an earlier drop-in can override the lock.
    # A lock that does not do what it says is removed, not left half-working.
    local why=""
    [ "$(effective authorizedkeysfile)" = "$LOCK_KEYS" ] || why="AuthorizedKeysFile"
    [ "$(passwords)" = "refused" ] || why="${why:+$why and }PasswordAuthentication/KbdInteractiveAuthentication"
    if [ -n "$why" ]; then
        stop_expiry
        rm -f "$LOCK_CONF"
        reload_sshd
        fail "lock removed: an earlier file in /etc/ssh/sshd_config(.d) sets $why, and sshd keeps the first value"
    fi
    state
}

do_off() {
    stop_expiry
    if [ -f "$LOCK_CONF" ]; then
        # Only the conf: removing the keys file before sshd re-reads would refuse everybody.
        rm -f "$LOCK_CONF"
        reload_sshd || fail "lock file removed but sshd would not reload; it may still be in force"
    fi
    state
}

# ----------------------------------------------------------- controller side

SELF="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)/$(basename "${BASH_SOURCE[0]:-$0}")"

squote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

# remote_one <host> <action> [args...] -> prints the target's output; returns 0 on SSH_LOCK_OK
remote_one() {
    local host="$1" cmd="bash -s --" arg out
    shift
    for arg in "$@"; do cmd+=" $(squote "$arg")"; done
    out=$(ssh -A ${SSH_LOCK_USER:+-l "$SSH_LOCK_USER"} -o BatchMode=yes -o ConnectTimeout=15 \
        -o StrictHostKeyChecking=accept-new "$host" "$cmd" < "$SELF" 2>&1)
    printf '%s\n' "$out" | sed "s/^/[$host] /"
    printf '%s\n' "$out" | grep -q '^SSH_LOCK_OK' && ! printf '%s\n' "$out" | grep -q '^SSH_LOCK_FAILED'
}

extra_keys() {
    [ -n "${SSH_LOCK_EXTRA_KEYS:-}" ] || return 0
    [ -r "$SSH_LOCK_EXTRA_KEYS" ] || { echo "warning: cannot read $SSH_LOCK_EXTRA_KEYS" >&2; return 0; }
    cat "$SSH_LOCK_EXTRA_KEYS"
}

check_agent() {
    [ -n "${SSH_AUTH_SOCK:-}" ] || fail "no SSH agent here (SSH_AUTH_SOCK unset); start one: eval \$(ssh-agent) && ssh-add"
    ssh-add -L >/dev/null 2>&1 || fail "the SSH agent holds no keys; run ssh-add"
}

do_remote() {
    local hosts="${1:-}" action="${2:-}" rc=0 h
    [ -n "$hosts" ] && [ -n "$action" ] || fail "usage: $0 remote <host[,host...]> <on|off|status> [minutes] [reason]"
    shift 2
    if [ "$action" = on ]; then
        check_agent
        set -- "${1:-120}" "${2:-${SSH_LOCK_REASON:-maintenance by $(id -un)@$(hostname)}}" "$(extra_keys)"
    fi
    for h in ${hosts//,/ }; do
        remote_one "$h" "$action" "$@" || rc=1
    done
    return $rc
}

do_hold() {
    local hosts="${1:-}"
    [ -n "$hosts" ] || fail "usage: $0 hold <host[,host...]> -- <command...>"
    shift
    [ "${1:-}" = "--" ] && shift
    [ $# -gt 0 ] || fail "usage: $0 hold <host[,host...]> -- <command...>"
    check_agent

    # Globals, not locals: the EXIT trap runs after this function's scope is gone.
    HOLD_HOSTS="$hosts"
    HOLD_LEASE="${SSH_LOCK_LEASE:-30}"
    [[ "$HOLD_LEASE" =~ ^[1-9][0-9]*$ ]] || fail "SSH_LOCK_LEASE must be a positive integer"
    HOLD_REASON="${SSH_LOCK_REASON:-a run by $(id -un)@$(hostname)}"
    HOLD_KEYS=$(extra_keys)
    local renew=$(( HOLD_LEASE * 60 / 3 ))   # two renewals may fail before it lapses

    lease_all
    trap release_all EXIT
    trap 'exit 130' INT TERM
    ( while sleep "$renew"; do lease_all; done ) &
    RENEWER=$!

    "$@"
    exit $?                               # EXIT trap releases
}

lease_all() {
    local h
    for h in ${HOLD_HOSTS//,/ }; do
        remote_one "$h" on "$HOLD_LEASE" "$HOLD_REASON" "$HOLD_KEYS" >/dev/null \
            && echo "ssh_lock: held $h for $HOLD_LEASE min" >&2 \
            || echo "ssh_lock: WARNING could not hold $h; others can log in there" >&2
    done
}

release_all() {
    trap - EXIT INT TERM
    if [ -n "${RENEWER:-}" ]; then
        # Stop the renewer and any `ssh ... on` it has in flight, and wait, so no
        # renewal can land after the release below.
        { pkill -TERM -P "$RENEWER"; kill "$RENEWER"; wait "$RENEWER"; } 2>/dev/null
    fi
    local h
    for h in ${HOLD_HOSTS//,/ }; do
        remote_one "$h" off >/dev/null \
            && echo "ssh_lock: released $h" >&2 \
            || echo "ssh_lock: WARNING could not release $h; it lapses within $HOLD_LEASE min" >&2
    done
}

# --------------------------------------------------------------------- main

case "$ACTION" in
    install)   shift; do_install "$@" ;;
    uninstall) do_uninstall ;;
    status)    state ;;
    on)        shift; do_on "$@" ;;
    off)       do_off ;;
    remote)    shift; do_remote "$@"; exit $? ;;
    hold)      shift; do_hold "$@" ;;
    -h|--help|help) sed -n '2,29p' "$SELF" 2>/dev/null || true; exit 0 ;;
    *)         fail "unknown action '$ACTION' (install, uninstall, on, off, status, remote, hold)" ;;
esac

echo "SSH_LOCK_OK"
exit 0
