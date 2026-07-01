#!/bin/bash
set -euo pipefail

KIOSK_CONF=/etc/kiosk/kiosk.conf

if [[ ! -f "$KIOSK_CONF" ]]; then
    echo "kiosk-chromium: missing ${KIOSK_CONF} (run: sudo update-kiosk-url <url>)" >&2
    exit 1
fi

# shellcheck source=/dev/null
source "$KIOSK_CONF"

if [[ -z "${KIOSK_URL:-}" ]]; then
    echo "kiosk-chromium: KIOSK_URL not set in ${KIOSK_CONF}" >&2
    exit 1
fi

if [[ -n "${CHROMIUM_BIN:-}" ]]; then
    CHROMIUM="$CHROMIUM_BIN"
else
    CHROMIUM=$(command -v chromium || command -v chromium-browser || true)
fi

if [[ -z "$CHROMIUM" || ! -x "$CHROMIUM" ]]; then
    echo "kiosk-chromium: chromium binary not found" >&2
    exit 1
fi

export DISPLAY="${DISPLAY:-:0}"
export XAUTHORITY="${XAUTHORITY:-${HOME}/.Xauthority}"

# Avoid gnome-keyring "Unlock keyring" prompt on autologin.
export GNOME_KEYRING_CONTROL=""
export CHROMIUM_FLAGS="${CHROMIUM_FLAGS:---password-store=basic}"

if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" && -d "/run/user/$(id -u)" ]]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
fi

if command -v xdpyinfo >/dev/null 2>&1; then
    for _ in $(seq 1 120); do
        xdpyinfo >/dev/null 2>&1 && break
        sleep 1
    done
    if ! xdpyinfo >/dev/null 2>&1; then
        echo "kiosk-chromium: X display ${DISPLAY} not ready" >&2
        exit 1
    fi
fi

KIOSK_PROFILE="${KIOSK_CHROMIUM_DIR:-${HOME}/.local/share/kiosk-chromium}"
HOSTNAME_MARKER="${KIOSK_PROFILE}/.kiosk-hostname"
mkdir -p "$KIOSK_PROFILE"

chromium_running() {
    pgrep -x chromium >/dev/null 2>&1 || pgrep -x chromium-browser >/dev/null 2>&1
}

chromium_lock_from_other_host() {
    local lock="$1"
    [[ -L "$lock" ]] || return 1
    local target lock_host
    target=$(readlink "$lock" 2>/dev/null || true)
    [[ -n "$target" ]] || return 1
    lock_host="${target%%-*}"
    [[ -n "$lock_host" && "$lock_host" != "$(hostname)" ]]
}

clear_chromium_locks_in_dir() {
    local dir="$1"
    rm -f "${dir}/SingletonLock" "${dir}/SingletonSocket" "${dir}/SingletonCookie"
}

clear_stale_chromium_locks() {
    local dir lock current_host stored_host="" reason=""

    current_host=$(hostname)
    if [[ -f "$HOSTNAME_MARKER" ]]; then
        stored_host=$(tr -d '\n' < "$HOSTNAME_MARKER")
    fi

    if [[ -n "$stored_host" && "$stored_host" != "$current_host" ]]; then
        reason="hostname changed (${stored_host} -> ${current_host})"
    fi

    for dir in "$KIOSK_PROFILE" "${HOME}/.config/chromium"; do
        [[ -d "$dir" ]] || continue
        lock="${dir}/SingletonLock"
        [[ -e "$lock" ]] || continue

        if chromium_running; then
            continue
        fi

        if [[ -z "$reason" ]] && chromium_lock_from_other_host "$lock"; then
            reason="lock from another host ($(readlink "$lock" 2>/dev/null || echo unknown))"
        fi

        if [[ -n "$reason" ]]; then
            echo "kiosk-chromium: clearing locks in ${dir} (${reason})" >&2
        fi
        clear_chromium_locks_in_dir "$dir"
    done

    printf '%s\n' "$current_host" > "$HOSTNAME_MARKER"
}

if ! chromium_running; then
    clear_stale_chromium_locks
fi

exec "$CHROMIUM" \
    --user-data-dir="$KIOSK_PROFILE" \
    --kiosk \
    --noerrdialogs \
    --disable-infobars \
    --disable-session-crashed-bubble \
    --no-first-run \
    --disable-translate \
    --disable-notifications \
    --disable-features=TranslateUI \
    --overscroll-history-navigation=0 \
    --check-for-update-interval=31536000 \
    --disable-gpu \
    --disable-dev-shm-usage \
    --no-sandbox \
    --password-store=basic \
    "$KIOSK_URL"
