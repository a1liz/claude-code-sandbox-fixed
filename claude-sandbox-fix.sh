#!/bin/bash
# ============================================================
# Claude Desktop Sandbox Fix — portable, multi-Mac safe
# Fixes: "sandbox can't start" / rootfs.img missing
#
# Root cause: Claude Desktop (Electron) cannot reach
# api.anthropic.com in region-blocked networks. The VM
# sandbox image (rootfs.img, ~10GB) never downloads.
#
# Solution: Clear VM bundle + let TUN/proxy do its job.
#
# Usage:
#   chmod +x claude-sandbox-fix.sh
#   ./claude-sandbox-fix.sh          # fix
#   ./claude-sandbox-fix.sh --status # check only
#   ./claude-sandbox-fix.sh --reset  # nuke VM + force re-download
# ============================================================

set -uo pipefail

# ── Colors ──────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; NC='\033[0m'; BOLD='\033[1m'

log_info()  { echo -e "${GREEN}[OK]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[!!]${NC}  $*"; }
log_error() { echo -e "${RED}[XX]${NC} $*"; }
log_step()  { echo -e "${BLUE}[--]${NC} $*"; }
log_hdr()   { echo -e "${BOLD}$*${NC}"; }

# ── Detection ───────────────────────────────────────────────

detect_claude_data_dir() {
    # Claude has two deployment modes:
    #   "3p"  -> ~/Library/Application Support/Claude-3p
    #   "1p"  -> ~/Library/Application Support/Claude
    # We check both; 3p takes priority if it has a vm_bundles dir.

    local d1="$HOME/Library/Application Support/Claude-3p"
    local d2="$HOME/Library/Application Support/Claude"

    if [ -f "$d1/claude_desktop_config.json" ]; then
        DEPLOY_MODE=$(python3 -c "
import json
try:
    with open('$d1/claude_desktop_config.json') as f:
        c = json.load(f)
    print(c.get('deploymentMode','unknown'))
except: print('unknown')
" 2>/dev/null)
        if [ "$DEPLOY_MODE" = "3p" ]; then
            DATA_DIR="$d1"; LOG_DIR="$HOME/Library/Logs/Claude-3p"
            return
        fi
    fi

    if [ -f "$d2/claude_desktop_config.json" ]; then
        DATA_DIR="$d2"; LOG_DIR="$HOME/Library/Logs/Claude"; return
    fi

    # Fallback: use whichever exists
    if [ -d "$d1" ]; then DATA_DIR="$d1"; LOG_DIR="$HOME/Library/Logs/Claude-3p"
    elif [ -d "$d2" ]; then DATA_DIR="$d2"; LOG_DIR="$HOME/Library/Logs/Claude"
    else DATA_DIR="$d1"; LOG_DIR="$HOME/Library/Logs/Claude-3p"; fi
}

CLAUDE_APP="/Applications/Claude.app"
MODE="${1:-fix}"

detect_claude_data_dir

BUNDLE_DIR="$DATA_DIR/vm_bundles/claudevm.bundle"
VM_LOG="$LOG_DIR/cowork_vm_node.log"

# ── Status check ────────────────────────────────────────────

check_status() {
    echo ""
    log_hdr "═══ Claude Desktop Sandbox Status ═══"
    echo ""

    # App
    if [ -d "$CLAUDE_APP" ]; then
        local ver=$(defaults read "$CLAUDE_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "?")
        log_info "Claude Desktop: v$ver"
    else
        log_error "Claude.app not found at $CLAUDE_APP"; return 1
    fi

    # Deployment
    log_info "Data dir: $DATA_DIR"
    log_info "Deployment: ${DEPLOY_MODE:-unknown}"

    # Hypervisor
    local hv=$(sysctl -n kern.hv_support 2>/dev/null || echo 0)
    [ "$hv" -eq 1 ] && log_info "Hypervisor: supported" || log_error "Hypervisor: NOT supported"

    # VM bundle
    if [ -f "$BUNDLE_DIR/rootfs.img" ]; then
        local sz=$(du -sh "$BUNDLE_DIR/rootfs.img" 2>/dev/null | awk '{print $1}')
        log_info "rootfs.img: PRESENT ($sz)"
        log_info "Bundle finalized: YES"
        return 0
    else
        log_warn "rootfs.img: MISSING"
        # Check for partial download
        local tmp=$(find "$BUNDLE_DIR" -name "rootfs.img" -maxdepth 2 2>/dev/null)
        if [ -n "$tmp" ]; then
            local sz=$(du -sh "$tmp" 2>/dev/null | awk '{print $1}')
            log_warn "Partial download in temp dir: $tmp ($sz)"
        fi
        return 1
    fi
}

# ── Network check ───────────────────────────────────────────

check_network() {
    local code
    code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 10 \
        https://api.anthropic.com/ 2>/dev/null || echo "000")

    case "$code" in
        403|401) log_info "api.anthropic.com: reachable (HTTP $code)"; return 0 ;;
        200|301|302) log_info "api.anthropic.com: reachable (HTTP $code)"; return 0 ;;
        *) log_warn "api.anthropic.com: HTTP $code — may be blocked"; return 1 ;;
    esac
}

check_tun() {
    # Check if TUN interface is active (Clash Pro / Mihomo / VPN)
    local tun_iface
    tun_iface=$(ifconfig 2>/dev/null | grep -E "^utun[0-9]+:" | head -5 | awk -F: '{print $1}')
    if [ -n "$tun_iface" ]; then
        log_info "TUN interfaces: $(echo $tun_iface | tr '\n' ' ')"
        return 0
    fi

    # Also check system proxy
    local proxy_host proxy_port
    proxy_host=$(scutil --proxy 2>/dev/null | grep -E "HTTPProxy\s*:" | awk '{print $3}' || echo "")
    proxy_port=$(scutil --proxy 2>/dev/null | grep -E "HTTPPort\s*:" | awk '{print $3}' || echo "")
    if [ -n "$proxy_host" ] && [ -n "$proxy_port" ]; then
        log_info "HTTP proxy: $proxy_host:$proxy_port (TUN may not be active)"
        log_warn "HTTP proxy alone may NOT route VM traffic. TUN mode recommended."
        return 1
    fi

    log_warn "No TUN or proxy detected. Network to api.anthropic.com may fail."
    return 1
}

# ── Reset (force re-download) ───────────────────────────────

reset_vm() {
    log_step "Resetting VM bundle..."

    # Quit Claude
    if pgrep -x "Claude" > /dev/null 2>&1; then
        log_warn "Quitting Claude Desktop..."
        osascript -e 'quit app "Claude"' 2>/dev/null || true
        local waited=0
        while pgrep -x "Claude" > /dev/null 2>&1 && [ $waited -lt 15 ]; do
            sleep 1; waited=$((waited+1))
        done
        if pgrep -x "Claude" > /dev/null 2>&1; then
            log_warn "Force killing Claude..."
            pkill -9 -x "Claude" 2>/dev/null || true
            sleep 1
        fi
        log_info "Claude Desktop quit."
    fi

    # Remove VM bundle (safe: it's re-downloadable)
    if [ -d "$BUNDLE_DIR" ]; then
        log_info "Removing: $BUNDLE_DIR"
        rm -rf "$BUNDLE_DIR"
        log_info "VM bundle removed. Will be re-downloaded on next launch."
    fi

    # Also remove reinstall sentinel
    rm -f "$DATA_DIR/vm_bundles/claudevm.bundle/.auto_reinstall_attempted"

    # Remove VM logs for clean state
    rm -f "$VM_LOG"
    log_info "VM logs cleared."
}

# ── Fix ─────────────────────────────────────────────────────

do_fix() {
    echo ""
    log_hdr "╔═══════════════════════════════════════╗"
    log_hdr "║  Claude Desktop Sandbox Repair Tool  ║"
    log_hdr "╚═══════════════════════════════════════╝"
    echo ""

    # ── 1. Diagnose ──
    log_step "1/5 Environment check..."

    [ ! -d "$CLAUDE_APP" ] && { log_error "Claude.app not found."; exit 1; }

    local ver=$(defaults read "$CLAUDE_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "?")
    log_info "Claude Desktop v$ver | $(uname -m) | macOS $(sw_vers -productVersion 2>/dev/null)"
    log_info "Data: $DATA_DIR"

    # ── 2. Network ──
    log_step "2/5 Network check..."
    check_tun
    check_network

    # ── 3. VM status ──
    log_step "3/5 VM bundle check..."
    if [ -f "$BUNDLE_DIR/rootfs.img" ]; then
        local sz=$(du -sh "$BUNDLE_DIR/rootfs.img" 2>/dev/null | awk '{print $1}')
        log_info "rootfs.img: OK ($sz)"
        log_info "No fix needed. Run with --reset to force re-download."
    else
        log_warn "rootfs.img: MISSING"
    fi

    # ── 4. Reset ──
    log_step "4/5 Resetting VM state to trigger re-download..."
    reset_vm

    # ── 5. Summary ──
    echo ""
    log_hdr "════════════════════════════════════════"
    log_hdr "  DONE — VM bundle reset"
    log_hdr "════════════════════════════════════════"
    echo ""
    echo "  Next steps:"
    echo "  1. Ensure proxy/TUN is RUNNING"
    echo "  2. Launch Claude Desktop:  open -a Claude"
    echo "  3. Wait 20-40 min for rootfs.img download (~10GB)"
    echo "  4. Monitor:  tail -f '$VM_LOG'"
    echo ""
    echo "  Verify fix:"
    echo "    ./claude-sandbox-fix.sh --status"
    echo ""
    echo "  Re-run if needed:"
    echo "    ./claude-sandbox-fix.sh --reset  (nuke + re-download)"
    echo ""
}

# ── Main ────────────────────────────────────────────────────

case "${1:-}" in
    --status|-s|status)
        check_status
        echo ""
        check_tun
        check_network
        ;;
    --reset|-r|reset)
        reset_vm
        echo ""
        log_info "VM bundle reset. Launch Claude Desktop to re-download."
        ;;
    --help|-h|help)
        echo "Usage: $0 [--status|--reset|--help]"
        echo "  (no arg)  Full diagnostic + fix"
        echo "  --status  Check VM bundle & network only"
        echo "  --reset   Nuke VM bundle to force re-download"
        echo "  --help    This message"
        ;;
    *)
        do_fix
        ;;
esac
