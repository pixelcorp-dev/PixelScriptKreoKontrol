#!/usr/bin/env bash
# Kreo Mouse PixelDominion Script - WebHID udev setup (Pure Bash TUI)
# Zero external dependencies — built with ANSI escape codes

# ==========================================
# POSIX bootstrap — ensure we run under bash
# ==========================================
# The TUI relies on bash (arrays, read -n, [[ ]], $'...'), but the one-line
# install is `curl … | sh`. This prologue is POSIX-sh clean so `sh setup.sh`
# and `curl … | sh` both work: when we are not already bash we re-exec under
# bash. Invoked as a file → re-exec the file; piped (no readable $0) → re-fetch
# from the canonical URL under bash. KREO_REEXEC_GUARD stops an exec loop.
#
# "Already bash" is not just `BASH_VERSION` being set. Bash invoked as `sh`
# — macOS /bin/sh, and every distro that links /bin/sh → bash (Fedora, RHEL,
# Arch, openSUSE) — sets BASH_VERSION *and* turns on POSIX mode, where `echo -e`
# emits a literal "-e" and mangles every styled line the TUI prints. Debian and
# Ubuntu hide this because their /bin/sh is dash, which leaves BASH_VERSION
# unset and re-execs correctly. So treat POSIX mode as "not really bash" and
# re-exec into a real bash, which clears the mode.
_kreo_needs_bash=1
if [ -n "${BASH_VERSION:-}" ]; then
    case ":${SHELLOPTS:-}:" in
        *:posix:*) _kreo_needs_bash=1 ;;
        *) _kreo_needs_bash=0 ;;
    esac
fi

if [ "$_kreo_needs_bash" = 1 ]; then
    if [ -n "${KREO_REEXEC_GUARD:-}" ]; then
        echo "Error: failed to re-exec this installer under bash." >&2
        exit 1
    fi
    _kreo_bash="$(command -v bash 2>/dev/null || true)"
    if [ -n "$_kreo_bash" ]; then
        export KREO_REEXEC_GUARD=1
        # Prefer re-exec'ing our own file (sh setup.sh); it preserves args.
        if [ -f "$0" ] && [ -r "$0" ]; then
            exec "$_kreo_bash" "$0" "$@"
        fi
        # Piped: no source file on disk — re-fetch under bash. `install.sh`
        # becomes $0 in the re-exec so "$@" stays the real arguments.
        _kreo_url="${KREO_INSTALL_URL:-https://kontrol.kreo-tech.com/linux/install.sh}"
        if command -v curl >/dev/null 2>&1; then
            _kreo_src="$(curl -fsSL "$_kreo_url")" || {
                echo "Error: failed to download the installer from $_kreo_url" >&2
                exit 1
            }
            exec "$_kreo_bash" -c "$_kreo_src" install.sh "$@"
        elif command -v wget >/dev/null 2>&1; then
            _kreo_src="$(wget -qO- "$_kreo_url")" || {
                echo "Error: failed to download the installer from $_kreo_url" >&2
                exit 1
            }
            exec "$_kreo_bash" -c "$_kreo_src" install.sh "$@"
        fi
    fi
    echo "Error: this installer needs bash. Install bash and re-run, e.g.:  bash setup.sh" >&2
    exit 1
fi

# We use ${var,,}, mapfile-style features and associative-safe constructs that
# need bash 4+. Every Linux distro ships this; fail clearly otherwise.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    echo "Error: bash 4.0 or newer is required (found ${BASH_VERSION:-unknown})." >&2
    exit 1
fi

set -eo pipefail
shopt -s checkwinsize

# ==========================================
# Working Directory
# ==========================================
# Private 0700 temp dir for the generated rules file. Fail clearly if
# mktemp is missing or fails rather than proceeding with an empty path.
WORK_DIR=$(mktemp -d 2>/dev/null) || {
    echo "Error: Failed to create a temporary working directory (mktemp)." >&2
    exit 1
}

# ==========================================
# TTY Detection
# ==========================================
# Resolve a usable terminal fd for interactive I/O.
# /dev/tty is preferred (works when stdin is piped via curl).
# Falls back to stderr when /dev/tty is unavailable (e.g. uv/poe runner).
# Note: exec redirect failures are fatal in bash, so we probe with a
# subshell first to avoid killing the script.
if (exec 0</dev/tty) 2>/dev/null; then
    exec 9<>/dev/tty
else
    exec 9<&2
fi

# Remember the terminal settings so an interrupted `read -s` can never leave
# the user's shell with echo turned off.
STTY_SAVED=""
if [ -t 9 ]; then
    STTY_SAVED="$(stty -g <&9 2>/dev/null || true)"
fi

# ==========================================
# Traps & Cleanup
# ==========================================
# Defined after fd 9 exists so the cursor is always restored on the same
# fd it was hidden on. Runs on normal exit, on `set -e` failures, and on
# Ctrl+C (the INT handler exits, which then triggers this EXIT trap).
cleanup() {
    printf '\033[?25h' >&9 2>/dev/null || true
    if [ -n "$STTY_SAVED" ]; then
        stty "$STTY_SAVED" <&9 2>/dev/null || true
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'printf "\n" >&9 2>/dev/null || true; exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Helper to write to the resolved TTY
tty_print() {
    local fmt="$1"; shift
    # shellcheck disable=SC2059
    printf -- "$fmt" "$@" >&9
}

# ==========================================
# Color Palette
# ==========================================
C_PINK="\033[38;5;212m"
C_YELLOW="\033[38;5;220m"
C_GREEN="\033[38;5;78m"
C_GRAY="\033[38;5;240m"
C_RED="\033[38;5;196m"
C_BOLD="\033[1m"
C_DIM="\033[2m"
C_RESET="\033[0m"

# Honor the NO_COLOR convention (https://no-color.org) and dumb terminals:
# blank out every escape so output stays readable in logs.
if [ -n "${NO_COLOR:-}" ] || [ "${TERM:-}" = "dumb" ]; then
    C_PINK="" C_YELLOW="" C_GREEN="" C_GRAY="" C_RED="" C_BOLD="" C_DIM="" C_RESET=""
fi

# ==========================================
# Terminal Responsiveness
# ==========================================
# Sets TERM_ROWS / TERM_COLS. Asks the terminal on fd 9 directly: `tput` run
# inside $(...) has no tty on stdout and silently reports 80x24.
term_size() {
    local sz r=0 c=0
    sz="$(stty size <&9 2>/dev/null || true)"
    if [[ "$sz" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
        r="${BASH_REMATCH[1]}"
        c="${BASH_REMATCH[2]}"
    fi
    if [ "$c" -le 0 ]; then c="$(tput cols 2>/dev/null || echo 80)"; fi
    if [ "$r" -le 0 ]; then r="$(tput lines 2>/dev/null || echo 24)"; fi
    case "$c" in '' | *[!0-9]*) c=80 ;; esac
    case "$r" in '' | *[!0-9]*) r=24 ;; esac
    if [ "$c" -le 0 ]; then c=80; fi
    if [ "$r" -le 0 ]; then r=24; fi
    TERM_COLS=$c
    TERM_ROWS=$r
}

get_width() {
    term_size
    if [ "$TERM_COLS" -ge 100 ]; then
        echo 90
    elif [ "$TERM_COLS" -ge 75 ]; then
        echo 70
    else
        local w=$((TERM_COLS - 4))
        if [ "$w" -lt 20 ]; then w=20; fi
        echo "$w"
    fi
}

check_term_size() {
    term_size
    if [ "$TERM_COLS" -lt 50 ] || [ "$TERM_ROWS" -lt 12 ]; then
        styled_text "$C_YELLOW" "Warning: Terminal size ${TERM_COLS}x${TERM_ROWS} may be too small for optimal display."
        echo "Recommended minimum: 50x12. Press Enter to continue anyway..."
        read -r <&9 || true
    fi
}

# Clear the screen without `clear`, which exits non-zero (and so aborts the
# script under `set -e`) when TERM is unset or unknown.
clear_screen() {
    tty_print '\033[H\033[2J'
}

# Truncate text to a width (result in $REPLY) so a menu row never wraps — a
# wrapped row breaks the cursor-up redraw.
fit() {
    local w="$2"
    if [ "$w" -lt 4 ]; then w=4; fi
    REPLY="$1"
    if [ "${#REPLY}" -gt "$w" ]; then
        REPLY="${REPLY:0:$((w - 1))}…"
    fi
}

# ==========================================
# Styled Output
# ==========================================
# printf, not echo -e: message text is never interpreted as escapes.
styled_text() {
    local color="$1"; shift
    printf '%b%s%b\n' "$color" "$*" "$C_RESET"
}

styled_box() {
    local border_color="$1"; shift
    local width inner border line pad right_pad
    width=$(get_width)
    inner=$((width - 4))

    # NOT `tr ' ' '─'`: tr is byte-oriented and cannot map to a multi-byte
    # character. GNU tr (every Linux distro) has no multibyte support at all, so
    # it substitutes only the lead byte 0xE2 and emits invalid UTF-8 — corrupt
    # borders for real users. Bash's own substitution is multibyte-safe and
    # locale-independent.
    border=$(printf '%*s' $((inner + 2)) '')
    border=${border// /─}

    printf '\n  %b╭%s╮%b\n' "$border_color" "$border" "$C_RESET"
    for line in "$@"; do
        if [ "${#line}" -gt "$inner" ]; then line="${line:0:$inner}"; fi
        pad=$(((inner - ${#line}) / 2))
        right_pad=$((inner - ${#line} - pad))
        printf '  %b│%b %*s%s%*s %b│%b\n' \
            "$border_color" "$C_RESET" "$pad" "" "$line" "$right_pad" "" "$border_color" "$C_RESET"
    done
    printf '  %b╰%s╯%b\n\n' "$border_color" "$border" "$C_RESET"
}

code_block() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        echo "    $line"
    done
}

# ==========================================
# Smart Text Wrapping (for displaying udev rules)
# ==========================================
# Wraps long rule lines at ", " boundaries and ends each wrapped line with a
# backslash, which is genuine udev line-continuation syntax — so what is shown
# is still a valid rule.
smart_wrap() {
    local width="$1" line remaining chunk head
    while IFS= read -r line || [ -n "$line" ]; do
        if [ "${#line}" -le "$width" ]; then
            printf '%s\n' "$line"
            continue
        fi
        remaining="$line"
        while [ "${#remaining}" -gt "$width" ]; do
            chunk="${remaining:0:$((width - 2))}"
            head="${chunk%, *}" # drop from the LAST ", " onwards
            if [ "$head" = "$chunk" ] || [ "${#head}" -le 4 ]; then
                # No usable break point: hard break.
                printf '%s\\\n' "$chunk"
                remaining="${remaining:${#chunk}}"
            else
                printf '%s, \\\n' "$head"
                remaining="    ${remaining:$((${#head} + 2))}"
            fi
        done
        printf '%s\n' "$remaining"
    done
}

# ==========================================
# Pure Bash TUI: key reader
# ==========================================
# Sets KEY to: up | down | space | enter | all | quit | other.
# Returns 1 on EOF (terminal closed) — callers must treat that as "cancel",
# never as Enter (an empty read looks exactly like the Enter key).
read_key() {
    local ch seq=""
    KEY="other"
    IFS= read -rsn1 ch <&9 || return 1
    case "$ch" in
        $'\033')
            read -rsn2 -t 1 seq <&9 || true
            case "$seq" in
                '[A' | 'OA') KEY="up" ;;
                '[B' | 'OB') KEY="down" ;;
            esac
            ;;
        '') KEY="enter" ;;
        ' ') KEY="space" ;;
        k | K) KEY="up" ;;
        j | J) KEY="down" ;;
        a | A) KEY="all" ;;
        q | Q) KEY="quit" ;;
    esac
    return 0
}

# ==========================================
# Pure Bash TUI: Single Select Menu
# ==========================================
single_select() {
    local options=("$@")
    local cursor=0
    local num=${#options[@]}
    if [ "$num" -eq 0 ]; then return 1; fi

    _ss_render() {
        local i w
        term_size
        w=$((TERM_COLS - 6))
        for ((i = 0; i < num; i++)); do
            fit "${options[$i]}" "$w"
            if [ "$i" -eq "$cursor" ]; then
                tty_print '\r\033[K  %b❯%b %b%s%b\n' "$C_PINK" "$C_RESET" "$C_BOLD" "$REPLY" "$C_RESET"
            else
                tty_print '\r\033[K    %b%s%b\n' "$C_DIM" "$REPLY" "$C_RESET"
            fi
        done
    }

    tty_print '\033[?25l'
    _ss_render
    while true; do
        if ! read_key; then
            tty_print '\033[?25h'
            return 1
        fi
        case "$KEY" in
            up) cursor=$(((cursor - 1 + num) % num)) ;;
            down) cursor=$(((cursor + 1) % num)) ;;
            enter)
                tty_print '\033[?25h'
                echo "${options[$cursor]}"
                return 0
                ;;
            quit)
                tty_print '\033[?25h'
                return 1
                ;;
        esac
        tty_print '\033[%dA' "$num"
        _ss_render
    done
}

# ==========================================
# Pure Bash TUI: Multi Select Menu
# ==========================================
# Scrolls when the list is taller than the terminal. Set MS_PRESELECT_ALL=1 to
# start with everything ticked. Keys: ↑/↓ (or k/j), space toggle, a = all/none,
# Enter confirm, q cancel.
multi_select() {
    local options=("$@")
    local num=${#options[@]}
    local cursor=0 top=0 page i all
    local selected=()
    if [ "$num" -eq 0 ]; then return 1; fi
    for ((i = 0; i < num; i++)); do selected[i]="${MS_PRESELECT_ALL:-0}"; done

    term_size
    page=$((TERM_ROWS - 8))
    if [ "$page" -lt 3 ]; then page=3; fi
    if [ "$page" -gt "$num" ]; then page=$num; fi

    _ms_render() {
        local i idx w label mark footer count=0
        term_size
        w=$((TERM_COLS - 8))
        for ((i = 0; i < num; i++)); do
            if [ "${selected[i]}" -eq 1 ]; then count=$((count + 1)); fi
        done
        for ((i = 0; i < page; i++)); do
            idx=$((top + i))
            fit "${options[idx]}" "$w"
            label="$REPLY"
            if [ "${selected[idx]}" -eq 1 ]; then
                mark="${C_PINK}◉${C_RESET}"
            else
                mark="○"
            fi
            if [ "$idx" -eq "$cursor" ]; then
                tty_print '\r\033[K  %b❯%b %b %b%s%b\n' "$C_PINK" "$C_RESET" "$mark" "$C_BOLD" "$label" "$C_RESET"
            else
                tty_print '\r\033[K    %b %b%s%b\n' "$mark" "$C_DIM" "$label" "$C_RESET"
            fi
        done
        printf -v footer '  %d/%d selected · space: toggle · a: all/none · enter: confirm' "$count" "$num"
        fit "$footer" $((TERM_COLS - 2))
        tty_print '\r\033[K%b%s%b\n' "$C_GRAY" "$REPLY" "$C_RESET"
    }

    tty_print '\033[?25l'
    _ms_render
    while true; do
        if ! read_key; then
            tty_print '\033[?25h'
            return 1
        fi
        case "$KEY" in
            up) cursor=$(((cursor - 1 + num) % num)) ;;
            down) cursor=$(((cursor + 1) % num)) ;;
            space)
                if [ "${selected[cursor]}" -eq 1 ]; then
                    selected[cursor]=0
                else
                    selected[cursor]=1
                fi
                ;;
            all)
                all=1
                for ((i = 0; i < num; i++)); do
                    if [ "${selected[i]}" -eq 0 ]; then all=0; fi
                done
                for ((i = 0; i < num; i++)); do
                    if [ "$all" -eq 1 ]; then selected[i]=0; else selected[i]=1; fi
                done
                ;;
            enter)
                tty_print '\033[?25h'
                for ((i = 0; i < num; i++)); do
                    if [ "${selected[i]}" -eq 1 ]; then
                        echo "${options[$i]}"
                    fi
                done
                return 0
                ;;
            quit)
                tty_print '\033[?25h'
                return 1
                ;;
        esac
        # Keep the cursor inside the visible window.
        if [ "$cursor" -lt "$top" ]; then top=$cursor; fi
        if [ "$cursor" -ge $((top + page)) ]; then top=$((cursor - page + 1)); fi
        tty_print '\033[%dA' $((page + 1))
        _ms_render
    done
}

# ==========================================
# Pure Bash TUI: Spinner
# ==========================================
# Runs "$@" in the background with an animated spinner and returns its exit
# status. The command's output is captured and only shown if it fails (output
# printed under a spinner would corrupt the animation). Never aborts the
# caller under `set -e` — the status is always returned.
spinner() {
    local message="$1"; shift
    local log="$WORK_DIR/spinner.log" rc=0 pid i=0
    local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')

    if [ ! -t 9 ]; then
        "$@" >"$log" 2>&1 || rc=$?
    else
        "$@" >"$log" 2>&1 &
        pid=$!
        tty_print '\033[?25l'
        while kill -0 "$pid" 2>/dev/null; do
            tty_print '\r\033[K  %b%s%b %s' "$C_PINK" "${frames[$i]}" "$C_RESET" "$message"
            i=$(((i + 1) % ${#frames[@]}))
            sleep 0.08
        done
        # `wait` returns the child's status; under `set -e` a bare failing
        # `wait` would kill the script before we could report it.
        wait "$pid" || rc=$?
        tty_print '\r\033[K\033[?25h'
    fi

    if [ "$rc" -ne 0 ] && [ -s "$log" ]; then
        cat "$log" >&2
    fi
    return "$rc"
}

# ==========================================
# Config & Branding
# ==========================================
BRAND_NAME="Kreo Mouse PixelDominion Script"

# Destination for the installed rules. Overridable so the test harness can
# point it at a sandbox instead of the real /etc tree.
RULES_DEST="${KREO_RULES_DEST:-/etc/udev/rules.d/70-kreo.rules}"

# ==========================================
# CLI flags (parsed in main)
# ==========================================
KREO_DRY_RUN=0        # --dry-run: show what would happen, write nothing
KREO_UNINSTALL=0      # --uninstall: remove installed rules
KREO_ASSUME_YES=0     # --yes / --non-interactive: no TUI
KREO_LIST=0           # --list: print supported device ids and exit
KREO_DEVICES=""       # --devices a,b,c | all: non-interactive selection

# The device table is generated from the app's canonical DEVICE_REGISTRY
# (apps/web/src/webhid/deviceConfig.ts) so it can never drift. One entry per
# unique USB VID:PID; the label joins every Kreo product that shares that id.
# Regenerate with `pnpm installer:generate`; CI verifies it stays in sync.
# === BEGIN GENERATED DEVICE LIST — DO NOT EDIT (pnpm installer:generate) ===
SUPPORTED_DEVICES_LIST=(
    "3554:f511|Anzu & Chimera V2 (wired)"
    "3554:f512|Anzu & Chimera V2 (wireless)"
    "3554:f5d5|Kreo Axis (wireless)"
    "3554:fb0c|Kreo Ikarus (wired)"
    "3554:fb0e|Kreo Ikarus (wireless)"
    "3554:fb5b|Kreo Anzu V2 (wired)"
    "3554:fb5c|Kreo Anzu V2 (wireless)"
    "30fa:1440|Kreo Harpy (wired)"
    "30fa:1550|Kreo Harpy Pro (wired)"
    "04f3:026e|Kreo Hawk Pro (wired)"
    "04f3:026f|Kreo Hawk Pro (wireless)"
    "3151:5006|Kreo Swarm 65 (wireless)"
    "3151:5002|Kreo Swarm 65 (wired)"
    "258a:010c|Kreo Swarm 75 / Kreo Hive 65 / Kreo Hive 75 V2 / Kreo Hive 98 V2 (wired)"
    "3554:fa09|Kreo Swarm 75 (wireless)"
)
# === END GENERATED DEVICE LIST ===

SELECTED_DEVICES=()
DETECTED_DEVICES=()
DETECTED_NAMES=()

# ==========================================
# Constraints Verification
# ==========================================
check_environment() {
    if [ -n "${KREO_OS_OVERRIDE:-}" ]; then return 0; fi

    local os_kernel os_release
    os_kernel=$(uname -s)

    if [ "$os_kernel" = "Darwin" ]; then
        styled_text "$C_RED" "Error: macOS Detected."
        echo "WebHID Udev rules are a Linux-specific construct. This script cannot run on macOS."
        exit 1
    fi

    if [ "$os_kernel" != "Linux" ]; then
        styled_text "$C_RED" "Error: Unsupported operating system ($os_kernel)."
        echo "This installer only supports Linux (udev)."
        exit 1
    fi

    os_release=$(uname -r | tr '[:upper:]' '[:lower:]')
    if [[ "$os_release" == *"microsoft"* ]] || [[ "$os_release" == *"wsl"* ]]; then
        styled_text "$C_RED" "Error: Windows Subsystem for Linux (WSL) Detected."
        echo "WebHID USB devices must be passed through directly via usbipd on Windows. Udev rules inside WSL will not natively bridge the host browser."
        exit 1
    fi
}

# ==========================================
# System detection & guidance (distro / logind / packaging)
# ==========================================
# Read a field from os-release without sourcing it (never execute that file).
_osr_field() {
    local field="$1" osr="${OS_RELEASE_MOCK:-/etc/os-release}"
    [ -r "$osr" ] || return 1
    local val
    val="$(grep -E "^${field}=" "$osr" 2>/dev/null | head -n1 | cut -d= -f2- || true)"
    val="${val%\"}"
    val="${val#\"}"
    echo "$val"
}

detect_distro() {
    DISTRO_ID="$(_osr_field ID || true)"
    DISTRO_NAME="$(_osr_field NAME || true)"
    # Use if-blocks (not `test && assign`) so this returns 0 under `set -e`.
    if [ -z "$DISTRO_ID" ]; then DISTRO_ID="unknown"; fi
    if [ -z "$DISTRO_NAME" ]; then DISTRO_NAME="Linux"; fi
    return 0
}

# uaccess is applied by systemd-logind. Present when the seat runtime dir exists
# or loginctl is available. KREO_FORCE_LOGIND overrides it for tests (1/0).
has_logind() {
    if [ -n "${KREO_FORCE_LOGIND:-}" ]; then
        [ "$KREO_FORCE_LOGIND" = "1" ]
        return
    fi
    if [ -d /run/systemd/seats ]; then return 0; fi
    command -v loginctl >/dev/null 2>&1
}

# Access-strategy guidance: uaccess on logind systems, group fallback otherwise.
print_access_notes() {
    if has_logind; then
        styled_text "$C_GRAY" "Access is granted to the logged-in user via the 'uaccess' tag (systemd-logind)."
    else
        styled_text "$C_YELLOW" "No systemd-logind detected — access falls back to group membership."
        styled_text "$C_GRAY" "Add yourself to the 'input' group (or 'plugdev' on some distros), then re-login:"
        styled_text "$C_GRAY" '  sudo usermod -aG input "$USER"'
    fi
}

# Packaging-specific extra steps. The udev node alone is not enough for Flatpak
# browsers (they need an explicit device permission); Snap is covered by the
# snap tags already in the rule.
print_packaging_notes() {
    if command -v flatpak >/dev/null 2>&1; then
        local apps app
        apps="$(flatpak list --app --columns=application 2>/dev/null | grep -iE 'chrome|chromium|brave|vivaldi|edge|opera' || true)"
        if [ -n "$apps" ]; then
            styled_text "$C_YELLOW" "Flatpak browser detected — also grant it device access:"
            while IFS= read -r app; do
                if [ -z "$app" ]; then continue; fi
                styled_text "$C_GRAY" "  flatpak override --user --device=all $app"
            done <<< "$apps"
        fi
    fi
    if command -v snap >/dev/null 2>&1; then
        # Capture first: `snap list | grep -q` under pipefail can report
        # failure (SIGPIPE) even when grep matched.
        local snaps
        snaps="$(snap list 2>/dev/null || true)"
        if grep -qiE 'chromium|chrome' <<< "$snaps"; then
            styled_text "$C_GRAY" "Snap Chromium detected — the rule includes snap tags; replug the device after install."
        fi
    fi
}

# ==========================================
# Logic
# ==========================================
detect_devices() {
    DETECTED_DEVICES=()
    local sys_dir="${SYS_USB_DIR:-/sys/bus/usb/devices}"
    if [ ! -d "$sys_dir" ] || [ ! -r "$sys_dir" ]; then return 1; fi
    shopt -s nullglob
    local dev vid pid ident item id_group
    for dev in "$sys_dir"/*; do
        if [ -f "$dev/idVendor" ] && [ -f "$dev/idProduct" ]; then
            vid=$(cat "$dev/idVendor" 2>/dev/null) || continue
            pid=$(cat "$dev/idProduct" 2>/dev/null) || continue
            # Only trust well-formed 4-hex-digit USB ids; ignore anything else.
            [[ "$vid" =~ ^[0-9a-fA-F]{4}$ ]] || continue
            [[ "$pid" =~ ^[0-9a-fA-F]{4}$ ]] || continue
            ident="${vid,,}:${pid,,}"
            for item in "${SUPPORTED_DEVICES_LIST[@]}"; do
                id_group="${item%%|*}"
                # Exact, comma-bounded match — never a loose substring match.
                if [[ ",$id_group," == *",$ident,"* ]]; then
                    DETECTED_DEVICES+=("$ident")
                    break
                fi
            done
        fi
    done
    shopt -u nullglob
}

# Fill DETECTED_NAMES with the (de-duplicated) labels of connected devices, in
# registry order.
collect_detected_names() {
    DETECTED_NAMES=()
    detect_devices || true
    local item id_group ident
    for item in "${SUPPORTED_DEVICES_LIST[@]}"; do
        id_group="${item%%|*}"
        for ident in "${DETECTED_DEVICES[@]}"; do
            if [[ ",$id_group," == *",$ident,"* ]]; then
                DETECTED_NAMES+=("${item#*|}")
                break
            fi
        done
    done
}

is_selected() {
    local n
    for n in "${SELECTED_DEVICES[@]}"; do
        if [ "$n" = "$1" ]; then return 0; fi
    done
    return 1
}

is_nixos() {
    [ "$(_osr_field ID || true)" = "nixos" ]
}

# One udev rule line for a VID/PID pair (shared by the file and NixOS output).
udev_rule_line() {
    printf 'SUBSYSTEM=="hidraw", ATTRS{idVendor}=="%s", ATTRS{idProduct}=="%s", MODE:="0660", GROUP="input", TAG+="uaccess", TAG+="snap_chromium_chromium", TAG+="snap_chromium_chromedriver"' "$1" "$2"
}

generate_nixos() {
    styled_box "$C_PINK" "NixOS Detected!" "Udev rules must be declarative here."

    local nl=$'\n' code item name id_group ident vid pid
    local -a ids
    code="services.udev.extraRules = ''${nl}"
    for item in "${SUPPORTED_DEVICES_LIST[@]}"; do
        name="${item#*|}"
        if ! is_selected "$name"; then continue; fi
        id_group="${item%%|*}"
        code="${code}  # ${name}${nl}"
        IFS=',' read -ra ids <<< "$id_group"
        for ident in "${ids[@]}"; do
            vid="${ident%:*}"
            pid="${ident#*:}"
            code="${code}  $(udev_rule_line "$vid" "$pid")${nl}"
        done
    done
    code="${code}'';"

    styled_text "$C_PINK" "Add this to your configuration.nix:"
    printf '%s\n' "$code" | code_block
    echo ""
    styled_text "$C_GRAY" "Then run: sudo nixos-rebuild switch"
}

generate_udev_rules_file() {
    RULE_FILE="$WORK_DIR/70-kreo.rules"
    local item name id_group ident vid pid
    local -a ids
    {
        echo "# Generated by ${BRAND_NAME} — grants WebHID access to Kreo devices."
        echo ""
        for item in "${SUPPORTED_DEVICES_LIST[@]}"; do
            name="${item#*|}"
            if ! is_selected "$name"; then continue; fi
            id_group="${item%%|*}"
            echo "# ${name}"
            IFS=',' read -ra ids <<< "$id_group"
            for ident in "${ids[@]}"; do
                vid="${ident%:*}"
                pid="${ident#*:}"
                udev_rule_line "$vid" "$pid"
                echo ""
            done
            echo ""
        done
    } > "$RULE_FILE"
}

# Verify we can escalate to root; friendly error on stderr if not. Call once
# before any privileged operation.
ensure_privilege() {
    if [ "$(id -u)" -eq 0 ]; then return 0; fi
    if command -v sudo >/dev/null 2>&1; then return 0; fi
    styled_text "$C_RED" "Error: This step needs root, but 'sudo' was not found." >&2
    styled_text "$C_GRAY" "Re-run this script as root, or install sudo, and try again." >&2
    return 1
}

# Run a command with root privileges — directly when already root, else via
# sudo. Avoids an unquoted "$SUDO" prefix (no word-splitting).
run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

# udevadm lives in /usr/sbin or /sbin, which many distros leave off a normal
# user's PATH — a plain `command -v udevadm` would wrongly report it missing.
find_udevadm() {
    local PATH="$PATH:/usr/sbin:/sbin:/usr/bin:/bin"
    command -v udevadm || true
}

# Reload the udev ruleset (systemd-udev / eudev). Never fatal.
reload_udev() {
    local udevadm
    udevadm="$(find_udevadm)"
    if [ -z "$udevadm" ]; then
        styled_text "$C_YELLOW" "Note: 'udevadm' not found; the reload step was skipped."
        styled_text "$C_GRAY" "Replug the device or reboot for the rules to take effect."
        return 0
    fi
    # Refresh sudo credentials in the foreground: a password prompt from a
    # background job would be overwritten by the spinner.
    if [ "$(id -u)" -ne 0 ]; then sudo -v 2>/dev/null || true; fi
    if spinner "Reloading Udev Rules..." run_priv sh -c '"$1" control --reload-rules && "$1" trigger' sh "$udevadm"; then
        return 0
    fi
    styled_text "$C_YELLOW" "Warning: could not reload the udev rules automatically."
    styled_text "$C_GRAY" "Replug the device or reboot for the rules to take effect."
    return 0
}

apply_udev_rules() {
    ensure_privilege || exit 1

    # Non-fatal: the rules set GROUP="input". If that group is missing the
    # group ownership won't apply, but the 'uaccess' tag still grants the
    # logged-in user access on logind-based systems, so we only warn.
    if command -v getent >/dev/null 2>&1 && ! getent group input >/dev/null 2>&1; then
        styled_text "$C_YELLOW" "Warning: group 'input' not found; relying on the 'uaccess' tag for access."
    fi

    styled_text "$C_GRAY" "Detected system: ${DISTRO_NAME:-Linux}"
    styled_text "$C_YELLOW" "We need to install the rules to $RULES_DEST"
    if [ -e "$RULES_DEST" ]; then
        styled_text "$C_GRAY" "An existing rules file will be replaced."
    fi
    if [ "$(id -u)" -ne 0 ]; then
        styled_text "$C_GRAY" "This requires sudo privileges."
    fi

    # install -D creates the directory if needed and sets world-readable mode
    # explicitly (a restrictive umask would otherwise be copied through).
    if run_priv install -D -m 0644 "$RULE_FILE" "$RULES_DEST"; then
        reload_udev
        echo ""
        styled_box "$C_PINK" "Success! You're ready to go." "$BRAND_NAME setup is complete."
        styled_text "$C_GRAY" "If your device is already plugged in, unplug and replug it once."
        print_access_notes
        print_packaging_notes
    else
        styled_text "$C_RED" "Error: Failed to install the Udev rules (copy to $RULES_DEST failed)."
        styled_text "$C_GRAY" "Check that you have sudo/root privileges and try again."
        exit 1
    fi
}

# --uninstall: remove the installed rules file and reload udev.
do_uninstall() {
    if [ ! -e "$RULES_DEST" ]; then
        styled_text "$C_GRAY" "Nothing to uninstall: $RULES_DEST not found."
        return 0
    fi
    if [ "$KREO_DRY_RUN" -eq 1 ]; then
        styled_box "$C_YELLOW" "Dry run — no changes will be made."
        styled_text "$C_GRAY" "Would remove: $RULES_DEST"
        return 0
    fi
    ensure_privilege || exit 1
    if run_priv rm -f "$RULES_DEST"; then
        reload_udev
        echo ""
        styled_box "$C_PINK" "Uninstalled." "$BRAND_NAME udev rules removed from $RULES_DEST."
    else
        styled_text "$C_RED" "Error: Failed to remove $RULES_DEST."
        exit 1
    fi
}

# --dry-run: show exactly what would be installed, touch nothing.
print_dry_run() {
    styled_box "$C_YELLOW" "Dry run — no changes will be made."
    if is_nixos; then
        generate_nixos
        return 0
    fi
    styled_text "$C_PINK" "Would install these rules to $RULES_DEST:"
    echo ""
    cat "$RULE_FILE"
    echo ""
    styled_text "$C_GRAY" "Then reload: sudo udevadm control --reload-rules && sudo udevadm trigger"
    echo ""
    print_access_notes
    print_packaging_notes
}

# ==========================================
# CLI: usage, listing, arg parsing
# ==========================================
print_usage() {
    cat <<EOF
${BRAND_NAME} — Linux WebHID udev-rules installer

Usage: setup.sh [options]

Options:
  (no options)        Interactive TUI (auto-detect or manual selection).
  --yes, -y           Non-interactive: install rules for detected devices
                      (or all supported devices if none are detected).
  --devices <ids>     Non-interactive: comma-separated VID:PIDs, or "all".
                      e.g. --devices 3554:fa09,258a:010c   |   --devices all
  --all               Shortcut for --devices all.
  --dry-run           Show what would be installed; write nothing.
  --uninstall         Remove the installed rules ($RULES_DEST) and reload udev.
  --list              Print supported device ids and exit.
  --help, -h          Show this help and exit.

Environment:
  KREO_RULES_DEST     Override the rules destination (default: $RULES_DEST).
  NO_COLOR            Disable ANSI colour.
EOF
}

list_devices() {
    styled_text "$C_PINK" "Supported devices (VID:PID — model):"
    local item
    for item in "${SUPPORTED_DEVICES_LIST[@]}"; do
        printf '  %s — %s\n' "${item%%|*}" "${item#*|}"
    done
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) KREO_DRY_RUN=1 ;;
            --uninstall) KREO_UNINSTALL=1 ;;
            --yes | -y | --non-interactive) KREO_ASSUME_YES=1 ;;
            --list) KREO_LIST=1 ;;
            --all) KREO_DEVICES="all" ;;
            --devices)
                shift
                if [ $# -eq 0 ]; then
                    echo "Error: --devices requires an argument." >&2
                    exit 2
                fi
                KREO_DEVICES="$1"
                ;;
            --devices=*) KREO_DEVICES="${1#*=}" ;;
            --help | -h)
                print_usage
                exit 0
                ;;
            *)
                echo "Error: unknown option '$1'." >&2
                print_usage >&2
                exit 2
                ;;
        esac
        shift
    done
}

# Populate SELECTED_DEVICES from --devices (comma-separated ids, or "all").
resolve_requested_devices() {
    SELECTED_DEVICES=()
    local item id_group name req found
    local -a reqs=()
    if [ "${KREO_DEVICES,,}" = "all" ]; then
        for item in "${SUPPORTED_DEVICES_LIST[@]}"; do
            SELECTED_DEVICES+=("${item#*|}")
        done
        return 0
    fi
    IFS=',' read -ra reqs <<< "$KREO_DEVICES"
    for req in "${reqs[@]}"; do
        req="${req//[[:space:]]/}"
        req="${req,,}"
        if [ -z "$req" ]; then continue; fi
        found=0
        for item in "${SUPPORTED_DEVICES_LIST[@]}"; do
            id_group="${item%%|*}"
            name="${item#*|}"
            if [[ ",$id_group," == *",$req,"* ]]; then
                found=1
                if ! is_selected "$name"; then SELECTED_DEVICES+=("$name"); fi
                break
            fi
        done
        if [ "$found" -eq 0 ]; then
            echo "Error: unknown device id '$req'. Run with --list to see supported ids." >&2
            exit 2
        fi
    done
}

# Non-interactive express: select detected devices, or all if none detected.
select_devices_noninteractive() {
    SELECTED_DEVICES=()
    collect_detected_names
    if [ ${#DETECTED_NAMES[@]} -gt 0 ]; then
        SELECTED_DEVICES=("${DETECTED_NAMES[@]}")
        return 0
    fi
    styled_text "$C_GRAY" "No Kreo devices detected — installing rules for all supported devices."
    local item
    for item in "${SUPPORTED_DEVICES_LIST[@]}"; do
        SELECTED_DEVICES+=("${item#*|}")
    done
}

# ==========================================
# Interactive TUI
# ==========================================
render_help_page() {
    local w ww sep
    clear_screen
    term_size
    w=$TERM_COLS
    ww=$((w - 1))
    if [ "$ww" -lt 30 ]; then ww=30; fi
    # Bash substitution, not `tr` — see the note in styled_box.
    sep=$(printf '%*s' "$w" '')
    sep=${sep// /─}

    if is_nixos; then
        styled_text "$C_PINK" "Preview (NixOS)"
        echo ""
        echo "No system scripts run automatically on NixOS."
        echo "A declarative block will be printed for you to copy into configuration.nix manually."
    else
        styled_text "$C_PINK" "Step 1: Copy the generated rules file"
        echo "$sep"
        echo ""
        echo "  sudo install -D -m 0644 '$RULE_FILE' $RULES_DEST"
        echo ""
        styled_text "$C_PINK" "Contents of the generated 70-kreo.rules:"
        echo "$sep"
        echo ""
        smart_wrap "$ww" < "$RULE_FILE"
        echo ""
        styled_text "$C_PINK" "Step 2: Reload the Udev rules engine"
        echo "$sep"
        echo ""
        echo "  sudo udevadm control --reload-rules"
        echo "  sudo udevadm trigger"
    fi
    echo ""
    styled_text "$C_GRAY" "(Press Enter to return, or resize your terminal)"
}

run_interactive() {
    local setup_mode="" raw_selection="" action="" preselect=0
    local HELP_RESIZED=0 rc item
    local available_names=()

    check_term_size

    clear_screen
    styled_box "$C_PINK" "Welcome to" "$BRAND_NAME WebHID Setup Engine"

    styled_text "$C_YELLOW" "Please select your setup mode:"
    echo ""
    setup_mode=$(single_select "Express Setup (Auto-Detect)" "Manual Setup (Select Devices)") || true
    if [ -z "$setup_mode" ]; then
        styled_text "$C_GRAY" "Setup cancelled."
        exit 0
    fi

    if [ "$setup_mode" = "Express Setup (Auto-Detect)" ]; then
        spinner "Scanning USB Bus..." sleep 0.6 || true
        collect_detected_names
        if [ ${#DETECTED_NAMES[@]} -gt 0 ]; then
            available_names=("${DETECTED_NAMES[@]}")
            preselect=1 # detected devices start ticked
        else
            styled_text "$C_RED" "No Kreo devices detected natively."
            styled_text "$C_GRAY" "Falling back to Manual Setup mode..."
            echo ""
            sleep 2
            for item in "${SUPPORTED_DEVICES_LIST[@]}"; do available_names+=("${item#*|}"); done
        fi
    else
        for item in "${SUPPORTED_DEVICES_LIST[@]}"; do available_names+=("${item#*|}"); done
    fi

    clear_screen
    styled_text "$C_PINK" "Select the devices you want to install rules for:"
    styled_text "$C_GRAY" "(Up/Down to navigate, Space to toggle, A for all/none, Enter to confirm, Q to cancel)"
    echo ""

    raw_selection=$(MS_PRESELECT_ALL=$preselect multi_select "${available_names[@]}") || true

    SELECTED_DEVICES=()
    if [ -n "$raw_selection" ]; then
        mapfile -t SELECTED_DEVICES <<< "$raw_selection"
    fi

    if [ ${#SELECTED_DEVICES[@]} -eq 0 ]; then
        styled_text "$C_GRAY" "No devices selected. Setup aborted."
        exit 0
    fi

    generate_udev_rules_file

    # The Transparency & Help Action Loop
    while true; do
        clear_screen
        styled_text "$C_GREEN" "You have selected ${#SELECTED_DEVICES[@]} device(s)."
        echo ""
        action=$(single_select "Proceed" "Show Commands (Help)" "Abort") || true
        if [ -z "$action" ] || [ "$action" = "Abort" ]; then
            styled_text "$C_GRAY" "Aborted by user."
            exit 0
        elif [ "$action" = "Show Commands (Help)" ]; then
            render_help_page

            HELP_RESIZED=0
            trap 'HELP_RESIZED=1' WINCH
            while true; do
                if [ "$HELP_RESIZED" -eq 1 ]; then
                    HELP_RESIZED=0
                    render_help_page
                fi
                rc=0
                read -t 1 -r <&9 2>/dev/null || rc=$?
                if [ "$rc" -eq 0 ]; then break; fi # Enter pressed
                if [ "$rc" -le 128 ]; then break; fi # EOF / read error (not a timeout)
            done
            trap - WINCH
        else
            break # Proceed selected
        fi
    done
}

# ==========================================
# Main
# ==========================================
main() {
    parse_args "$@"

    # Informational flags work on any OS, so handle them before the Linux check.
    if [ "$KREO_LIST" -eq 1 ]; then
        list_devices
        exit 0
    fi

    check_environment
    detect_distro

    if [ "$KREO_UNINSTALL" -eq 1 ]; then
        do_uninstall
        exit 0
    fi

    SELECTED_DEVICES=()
    if [ -n "$KREO_DEVICES" ]; then
        resolve_requested_devices
    elif [ "$KREO_ASSUME_YES" -eq 1 ]; then
        select_devices_noninteractive
    else
        if [ ! -t 9 ]; then
            echo "Error: no interactive terminal available." >&2
            echo "Re-run with --yes (auto-detect) or --devices <ids|all> for non-interactive use." >&2
            exit 2
        fi
        # Interactive TUI handles selection, preview, and the proceed/abort
        # confirmation; it generates RULE_FILE and returns once confirmed.
        run_interactive
    fi

    if [ ${#SELECTED_DEVICES[@]} -eq 0 ]; then
        styled_text "$C_GRAY" "No devices selected. Nothing to do."
        exit 0
    fi

    # (Re)generate from the final selection — idempotent for the TUI path.
    generate_udev_rules_file

    if [ "$KREO_DRY_RUN" -eq 1 ]; then
        print_dry_run
        exit 0
    fi

    if is_nixos; then
        generate_nixos
    else
        apply_udev_rules
    fi
}

main "$@"
