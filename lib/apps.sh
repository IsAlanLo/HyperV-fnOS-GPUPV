# lib/apps.sh - make fnOS apps see the GPU-P device.
#
# Why this exists
# ---------------
# CUDA/NVML working is not the same as an application seeing a GPU.  fnOS's
# libhwinfo (system monitor) and mediasrv (media server) enumerate GPUs with
# libpci over /sys/bus/pci/devices and only accept PCI class 0x0300 / 0x0302 /
# 0x0380.  Under GPU-P the only PCI device is Microsoft 1414:008e (class
# 0x030200, driver dxgkrnl), so they report zero GPUs while nvidia-smi is
# perfectly happy.  The photo album AI is a second, different gate: ai_manager
# asks the app center for an installed "Nvidia@sysapp" package, which GPU-P
# never installs because the guest uses the host's WSL userland.
#
# The fix is per service, never global:
#   * a private mount namespace with a synthesised /sys/bus/pci/devices and
#     /sys/class/drm that adds one fake 10de:<device> entry (real /sys untouched)
#   * for the photo app, a unix-socket HTTP proxy that adds one entry to
#     GET /rpc/v1/app/installed
#
# Credit: the approach for making 影视 / 相册 / 系统监控 recognise the vGPU was
# published by chenkedi on the fnOS forum -
#   https://club.fnnas.com/forum.php?mod=viewthread&tid=73297
#
# Design rules this module follows, because each one cost a debugging session:
#   * a service that is not installed is skipped, not failed - fnOS versions
#     differ in which of these units exist.
#   * the wrapper falls back to starting the service WITHOUT the view if the
#     view cannot be built.  Losing hardware transcoding is acceptable; taking
#     the media server down is not.
#   * --propagation slave is mandatory.  Without it, network shares mounted
#     after the service starts do not appear inside the namespace and every
#     transcode of a library on a CIFS/NFS share fails with "file not found".
#   * mediasrv realpath()s BOTH by-path links and silently skips the GPU if
#     either fails, so the card node must exist, not just the symlink.

APPS_LIB_DIR=/usr/local/lib/fnos-gpup
APPS_UNIT_DIR=/etc/systemd/system
APPS_VIEW_ROOT=/run/fnos-gpup
APPS_PROXY_SOCK=/run/fnos-gpup-ai/appcenter.sock
APPS_APPCENTER_SOCK=/run/com.trim.app.center.sock
APPS_MEDIASRV_CONF=/usr/trim/etc/mediasrv.conf
APPS_MEDIASRV_BACKUP=$APPS_LIB_DIR/mediasrv.conf.pre-gpup
APPS_PROXY_UNIT=fnos-gpup-ai-appcenter.service

# stage <dest> <mode> : read the body from stdin, verify it, install atomically.
_apps_install_file() {
	local dest=$1 mode=${2:-644}
	local tmp
	tmp=$(mktemp "${TMPDIR:-/tmp}/gpupv-apps.XXXXXX") || die "mktemp failed"
	if ! cat > "$tmp"; then rm -f "$tmp"; die "cannot stage $dest"; fi
	[ -s "$tmp" ] || { rm -f "$tmp"; die "empty body for $dest"; }
	if [ "$mode" = "755" ]; then
		if ! sh -n "$tmp" 2>/tmp/.gpupv-apps.err; then
			sed 's/^/  /' /tmp/.gpupv-apps.err
			rm -f "$tmp" /tmp/.gpupv-apps.err
			die "generated script for $dest failed sh -n - refusing to install it"
		fi
		rm -f /tmp/.gpupv-apps.err
	fi
	install -m "$mode" "$tmp" "$dest" || { rm -f "$tmp"; die "cannot install $dest"; }
	rm -f "$tmp"
	[ -s "$dest" ] || die "$dest is empty after install"
	return 0
}

_apps_unit_exists() {
	systemctl list-unit-files --no-legend --no-pager "$1" 2>/dev/null |
		grep -q "^$1"
}

_apps_gpu_slot() {
	"${NVIDIA_SMI:-/usr/lib/wsl/lib/nvidia-smi}" \
		--query-gpu=pci.bus_id --format=csv,noheader 2>/dev/null |
		head -1 | awk -F'[:.]' '{printf "0000:%s:%s.%s\n", $2, $3, $4}'
}

# ---------------------------------------------------------------------------
# generated wrappers
# ---------------------------------------------------------------------------

_apps_write_resmon_wrapper() {
	_apps_install_file "$APPS_LIB_DIR/run-resmon-gpup.sh" 755 <<'EOS'
#!/bin/sh
# Start resmon_service inside a private mount namespace where the GPU-P device
# is presented as a real NVIDIA PCI GPU.  The real /sys is never modified.
set -eu
VIEW=/run/fnos-gpup/resmon
/usr/bin/python3 /usr/local/lib/fnos-gpup/prepare_gpu_view.py "$VIEW" >/dev/null
exec /usr/bin/unshare -m --propagation slave /bin/sh -c '
set -eu
mount --bind "$1/sys-bus-pci-devices" /sys/bus/pci/devices
mount --bind "$1/sys-class-drm" /sys/class/drm
exec /usr/trim/bin/resmon_service
' sh "$VIEW"
EOS
}

_apps_write_mediasrv_wrapper() {
	_apps_install_file "$APPS_LIB_DIR/run-mediasrv-gpup.sh" 755 <<'EOS'
#!/bin/sh
# Start mediasrv inside a private mount namespace where the GPU-P device looks
# like a real NVIDIA PCI GPU.  --propagation slave keeps network shares that are
# mounted after startup visible inside the namespace, otherwise transcoding a
# library on a CIFS/NFS share fails with "file not found".
set -eu
VIEW=/run/fnos-gpup/mediasrv
# Never take the media server down because the GPU view could not be built.
if ! /usr/bin/python3 /usr/local/lib/fnos-gpup/prepare_gpu_view.py "$VIEW" >/dev/null 2>&1; then
	echo "run-mediasrv-gpup: GPU view unavailable, starting without it" >&2
	exec /usr/trim/bin/mediasrv -o /usr/trim/logs/mediasrv.log \
		-a /var/run/mediasrv.socket
fi
exec /usr/bin/unshare -m --propagation slave /bin/sh -c '
set -eu
mount --bind "$1/sys-bus-pci-devices" /sys/bus/pci/devices
mount --bind "$1/sys-class-drm" /sys/class/drm
exec /usr/trim/bin/mediasrv -o /usr/trim/logs/mediasrv.log \
	-a /var/run/mediasrv.socket
' sh "$VIEW"
EOS
}

_apps_write_ai_manager_wrapper() {
	_apps_install_file "$APPS_LIB_DIR/run-ai-manager-gpup.sh" 755 <<'EOS'
#!/bin/sh
# Start ai_manager with the app-center socket redirected to the compatibility
# proxy, so its "Nvidia@sysapp" check passes without installing a PCI driver.
set -eu
PROXY=/run/fnos-gpup-ai/appcenter.sock
REAL=/run/com.trim.app.center.sock
i=0
while [ ! -S "$PROXY" ] || [ ! -S "$REAL" ]; do
	i=$((i + 1))
	[ "$i" -gt 60 ] && { echo "run-ai-manager-gpup: socket timeout" >&2; exit 1; }
	sleep 1
done
exec /usr/bin/unshare -m --propagation slave /bin/sh -c '
set -eu
mount --bind "$1" "$2"
exec /usr/trim/bin/ai_manager
' sh "$PROXY" "$REAL"
EOS
}

_apps_write_proxy_unit() {
	_apps_install_file "$APPS_UNIT_DIR/$APPS_PROXY_UNIT" 644 <<EOS
[Unit]
Description=fnOS GPU-P app-center compatibility proxy
After=trim_app_center.service
Before=ai_manager.service

[Service]
Type=simple
RuntimeDirectory=fnos-gpup-ai
RuntimeDirectoryMode=0755
ExecStart=/usr/bin/python3 $APPS_LIB_DIR/appcenter_proxy.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOS
}

# ---------------------------------------------------------------------------
# mediasrv.conf
# ---------------------------------------------------------------------------

_apps_mediasrv_conf() {
	# Back up once, then set gpu.enable + gpu.selectedGpuSequence.  The sequence
	# is 1-based and indexes the NVIDIA GPUs in the private view, which holds
	# exactly one.
	[ -f "$APPS_MEDIASRV_CONF" ] || return 0
	/usr/bin/python3 - "$APPS_MEDIASRV_CONF" "$APPS_MEDIASRV_BACKUP" <<'PY'
import json, os, shutil, sys
conf, backup = sys.argv[1], sys.argv[2]
if not os.path.exists(backup):
    shutil.copy2(conf, backup)
    os.chmod(backup, 0o600)
with open(conf) as fh:
    cfg = json.load(fh)
gpu = cfg.get("gpu")
if not isinstance(gpu, dict):
    gpu = {}
    cfg["gpu"] = gpu
gpu["enable"] = True
gpu["selectedGpuSequence"] = 1
tmp = conf + ".tmp"
with open(tmp, "w") as fh:
    fh.write(json.dumps(cfg, separators=(",", ":")) + "\n")
os.chmod(tmp, 0o600)
os.replace(tmp, conf)
print("  gpu config: " + json.dumps(gpu))
PY
}

# ---------------------------------------------------------------------------
# commands
# ---------------------------------------------------------------------------

cmd_apps_status() {
	say "apps status"
	local slot
	slot=$(_apps_gpu_slot)
	if [ -n "$slot" ]; then
		mark_ok "GPU-P device reports slot $slot"
	else
		mark_fail "nvidia-smi did not report a PCI bus id"
	fi

	local t unit
	for t in resmon mediasrv photo; do
		case $t in
			resmon)  unit=resmon_service.service ;;
			mediasrv) unit=mediasrv.service ;;
			photo)   unit=ai_manager.service ;;
		esac
		if _apps_unit_exists "$unit"; then
			if [ -f "$APPS_UNIT_DIR/$unit.d/10-gpup.conf" ]; then
				mark_ok "$t: $unit adapted"
			else
				note "$t: $unit present, not adapted"
			fi
		else
			note "$t: $unit not installed on this box - skipped"
		fi
	done

	if [ -f "$APPS_MEDIASRV_CONF" ]; then
		note "mediasrv.conf: $(stat -c '%s bytes, mode %a' "$APPS_MEDIASRV_CONF")"
		[ -f "$APPS_MEDIASRV_BACKUP" ] && note "  backup: $APPS_MEDIASRV_BACKUP"
	fi
	[ -f "$APPS_LIB_DIR/prepare_gpu_view.py" ] &&
		note "view builder: $APPS_LIB_DIR/prepare_gpu_view.py"
	return 0
}

cmd_apps_install() {
	need_root apps install
	local only="resmon,mediasrv,photo"
	while [ $# -gt 0 ]; do
		case "$1" in
			--only) only=$2; shift 2 ;;
			*) shift ;;
		esac
	done
	say "apps install (--only $only)"

	[ -c /dev/dxg ] || die "/dev/dxg missing - run 'module' and 'loaders' first"
	[ -x "${NVIDIA_SMI:-/usr/lib/wsl/lib/nvidia-smi}" ] ||
		die "nvidia-smi missing - run 'loaders install' first"
	command -v /usr/bin/unshare >/dev/null 2>&1 ||
		die "unshare not found (util-linux)"

	install -d -m 755 "$APPS_LIB_DIR" || die "cannot create $APPS_LIB_DIR"
	asset_write prepare_gpu_view.py "$APPS_LIB_DIR/prepare_gpu_view.py" ||
		die "cannot materialise prepare_gpu_view.py"
	chmod 755 "$APPS_LIB_DIR/prepare_gpu_view.py"

	# build the view once so a broken GPU-P shows up here, not at boot
	sub "building the private /sys view"
	if /usr/bin/python3 "$APPS_LIB_DIR/prepare_gpu_view.py" \
			"$APPS_VIEW_ROOT/check" >/tmp/.gpupv-apps-view 2>&1; then
		mark_ok "view built ($(grep -o '"slot": "[^"]*"' /tmp/.gpupv-apps-view | cut -d'"' -f4))"
	else
		sed 's/^/  /' /tmp/.gpupv-apps-view
		rm -f /tmp/.gpupv-apps-view
		die "cannot build the view - fix GPU-P before adapting the apps"
	fi
	rm -f /tmp/.gpupv-apps-view

	case ",$only," in
		*,resmon,*)
			if _apps_unit_exists resmon_service.service; then
				sub "system monitor (resmon_service)"
				_apps_write_resmon_wrapper
				install -d -m 755 "$APPS_UNIT_DIR/resmon_service.service.d"
				_apps_install_file "$APPS_UNIT_DIR/resmon_service.service.d/10-gpup.conf" 644 <<'EOS'
[Service]
ExecStart=
ExecStart=/usr/local/lib/fnos-gpup/run-resmon-gpup.sh
EOS
				mark_ok "resmon_service adapted"
			else
				note "resmon_service not installed - skipped"
			fi
			;;
	esac

	case ",$only," in
		*,mediasrv,*)
			if _apps_unit_exists mediasrv.service; then
				sub "media server (mediasrv)"
				_apps_write_mediasrv_wrapper
				install -d -m 755 "$APPS_UNIT_DIR/mediasrv.service.d"
				_apps_install_file "$APPS_UNIT_DIR/mediasrv.service.d/10-gpup.conf" 644 <<'EOS'
[Service]
ExecStart=
ExecStart=/usr/local/lib/fnos-gpup/run-mediasrv-gpup.sh
EOS
				_apps_mediasrv_conf
				mark_ok "mediasrv adapted"
			else
				note "mediasrv not installed - skipped"
			fi
			;;
	esac

	case ",$only," in
		*,photo,*)
			if _apps_unit_exists ai_manager.service; then
				sub "photo album AI (ai_manager)"
				asset_write appcenter_proxy.py "$APPS_LIB_DIR/appcenter_proxy.py" ||
					die "cannot materialise appcenter_proxy.py"
				chmod 644 "$APPS_LIB_DIR/appcenter_proxy.py"
				_apps_write_ai_manager_wrapper
				_apps_write_proxy_unit
				install -d -m 755 "$APPS_UNIT_DIR/ai_manager.service.d"
				_apps_install_file "$APPS_UNIT_DIR/ai_manager.service.d/10-gpup.conf" 644 <<EOS
[Unit]
PartOf=$APPS_PROXY_UNIT
After=$APPS_PROXY_UNIT trim_app_center.service

[Service]
ExecStart=
ExecStart=$APPS_LIB_DIR/run-ai-manager-gpup.sh
EOS
				mark_ok "ai_manager adapted"
			else
				note "ai_manager not installed - skipped"
			fi
			;;
	esac

	systemctl daemon-reload || die "systemctl daemon-reload failed"
	if _apps_unit_exists "$APPS_PROXY_UNIT"; then
		systemctl enable "$APPS_PROXY_UNIT" >/dev/null 2>&1 || warn "enable $APPS_PROXY_UNIT failed"
		systemctl restart "$APPS_PROXY_UNIT" || warn "restart $APPS_PROXY_UNIT failed"
	fi
	local u
	for u in resmon_service.service mediasrv.service ai_manager.service; do
		_apps_unit_exists "$u" || continue
		[ -f "$APPS_UNIT_DIR/$u.d/10-gpup.conf" ] || continue
		systemctl restart "$u" || warn "restart $u failed"
	done

	sleep 2
	say "apps verify"
	cmd_apps_verify
}

cmd_apps_uninstall() {
	need_root apps uninstall
	local only="resmon,mediasrv,photo"
	while [ $# -gt 0 ]; do
		case "$1" in
			--only) only=$2; shift 2 ;;
			*) shift ;;
		esac
	done
	say "apps uninstall (--only $only)"

	case ",$only," in
		*,mediasrv,*)
			if [ -f "$APPS_MEDIASRV_BACKUP" ]; then
				install -m 600 "$APPS_MEDIASRV_BACKUP" "$APPS_MEDIASRV_CONF" &&
					note "restored $APPS_MEDIASRV_CONF from backup"
			fi
			rm -f "$APPS_UNIT_DIR/mediasrv.service.d/10-gpup.conf"
			rmdir "$APPS_UNIT_DIR/mediasrv.service.d" 2>/dev/null || true
			;;
	esac
	case ",$only," in
		*,photo,*)
			rm -f "$APPS_UNIT_DIR/ai_manager.service.d/10-gpup.conf"
			rmdir "$APPS_UNIT_DIR/ai_manager.service.d" 2>/dev/null || true
			systemctl disable --now "$APPS_PROXY_UNIT" >/dev/null 2>&1 || true
			rm -f "$APPS_UNIT_DIR/$APPS_PROXY_UNIT"
			;;
	esac
	case ",$only," in
		*,resmon,*)
			rm -f "$APPS_UNIT_DIR/resmon_service.service.d/10-gpup.conf"
			rmdir "$APPS_UNIT_DIR/resmon_service.service.d" 2>/dev/null || true
			;;
	esac

	systemctl daemon-reload || true
	local u
	for u in resmon_service.service mediasrv.service ai_manager.service; do
		_apps_unit_exists "$u" || continue
		systemctl restart "$u" || warn "restart $u failed"
	done
	mark_ok "adaptations removed (the real /sys was never touched)"
}

cmd_apps_verify() {
	local fail=0
	local t unit pid
	for t in resmon mediasrv photo; do
		case $t in
			resmon)  unit=resmon_service.service ;;
			mediasrv) unit=mediasrv.service ;;
			photo)   unit=ai_manager.service ;;
		esac
		_apps_unit_exists "$unit" || { note "$t: $unit not installed - skipped"; continue; }
		[ -f "$APPS_UNIT_DIR/$unit.d/10-gpup.conf" ] ||
			{ mark_fail "$t: not adapted"; fail=1; continue; }
		pid=$(systemctl show "$unit" -p MainPID --value 2>/dev/null)
		if [ -z "$pid" ] || [ "$pid" = 0 ]; then
			mark_fail "$t: $unit not running"; fail=1; continue
		fi
		if [ "$t" = "photo" ]; then
			local a b
			a=$(nsenter -t "$pid" -m stat -Lc %i "$APPS_APPCENTER_SOCK" 2>/dev/null)
			b=$(stat -Lc %i "$APPS_PROXY_SOCK" 2>/dev/null)
			if [ -n "$a" ] && [ "$a" = "$b" ]; then
				mark_ok "$t: ai_manager talks to the compatibility proxy"
			else
				mark_fail "$t: socket inode mismatch ($a vs $b)"; fail=1
			fi
			continue
		fi
		if nsenter -t "$pid" -m ls /sys/bus/pci/devices 2>/dev/null |
				grep -qE '^0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$'; then
			mark_ok "$t: private PCI view active in the $unit namespace"
		else
			mark_fail "$t: no NVIDIA PCI device in the $unit namespace"; fail=1
		fi
	done

	if [ -f "$APPS_MEDIASRV_CONF" ] && _apps_unit_exists mediasrv.service; then
		local info
		info=$(curl -sS --max-time 10 --unix-socket /var/run/mediasrv.socket \
			-H 'Content-Type: application/json' \
			-d '{"req":"media.gpuInfo"}' http://localhost/api/v1/media 2>/dev/null)
		case "$info" in
			*NVIDIA*working*true*|*working*true*NVIDIA*)
				mark_ok "media.gpuInfo reports the NVIDIA GPU working" ;;
			*)  mark_fail "media.gpuInfo: $(printf '%s' "$info" | cut -c1-160)"; fail=1 ;;
		esac
	fi

	if [ "$fail" -eq 0 ]; then
		note "still not proof: play a video and watch Video Encode, and run one"
		note "photo recognition - a card name in a list is not a working GPU."
	fi
	return "$fail"
}

cmd_apps() {
	local sub=${1:-status}
	[ $# -gt 0 ] && shift
	case "$sub" in
		status)    cmd_apps_status "$@" ;;
		install)   cmd_apps_install "$@" ;;
		uninstall|remove) cmd_apps_uninstall "$@" ;;
		verify)    cmd_apps_verify "$@" ;;
		*) die "apps: unknown subcommand '$sub' (status|install|uninstall|verify)" ;;
	esac
}
