#!/bin/sh
# Copyright 2026 The AgentBox Authors.

# Installs AgentBox on the node, or removes it with ACTION=uninstall. Runs in a privileged
# pod with the root filesystem of the node at /host. Safe to run again at any time: services
# are only restarted when something changed.
set -eu

H="${HOST_ROOT:-/host}"
DIR=/opt/agentbox
UNIT=/etc/systemd/system/agentbox-vmm.service
DROPIN=/etc/containerd/conf.d/agentbox.toml
OVERRIDE=/etc/systemd/system/containerd.service.d/50-agentbox.conf
CONFIG=/etc/containerd/config.toml
SHIM=/usr/local/bin/containerd-shim-agentbox-vmm-v2
CTL=/usr/local/bin/agentbox-ctl
MARK="# Managed by the AgentBox Helm chart"

log() { echo "[agentbox] $*"; }
die() { echo "[agentbox] ERROR: $*" >&2; exit 1; }
host() { nsenter -t 1 -m -u -i -n -p -- "$@"; }

# Replaces a host file with stdin, and fails if it was already the same.
put() {
    mkdir -p "$(dirname "$H$1")"
    cat > "$H$1.agentbox-new"
    if cmp -s "$H$1.agentbox-new" "$H$1"; then
        rm "$H$1.agentbox-new"
        return 1
    fi
    mv "$H$1.agentbox-new" "$H$1"
}

restart_containerd() {
    log "restarting containerd"
    host systemctl daemon-reload
    host systemctl restart containerd
}

# The command line of the containerd service
containerd_argv() {
    host systemctl show -p ExecStart --value containerd | sed -n 's/.*argv\[\]=\([^;]*[^; ]\) *;.*/\1/p' | tail -n 1
}

fetch() {
    log "downloading $1"
    wget -q -O "$3" "$1" || die "can not download $1"
    echo "$2  $3" | sha256sum -c - >/dev/null || die "wrong checksum: $1"
}

uninstall() {
    if pgrep -f "^$DIR/bin/cloud-hypervisor" >/dev/null; then
        die "AgentBox pods are still running on this node, delete them first"
    fi
    if [ -f "$H$UNIT" ] && ! grep -q "$MARK" "$H$UNIT"; then
        die "AgentBox on this node was not installed by this chart"
    fi
    if [ -e "$H$DROPIN" ] || [ -e "$H$OVERRIDE" ]; then
        rm -f "$H$DROPIN" "$H$OVERRIDE"
        sed -i "s#\"$DROPIN\", ##; /^imports = \[\]$/d" "$H$CONFIG"
        restart_containerd
    fi
    if [ -f "$H$UNIT" ]; then
        host systemctl disable --now agentbox-vmm
        rm -f "$H$UNIT"
        host systemctl daemon-reload
    fi
    for link in "$SHIM" "$CTL"; do
        case "$(readlink "$H$link" || true)" in "$DIR"/*) rm -f "$H$link" ;; esac
    done
    rm -rf "${H:?}$DIR"
    log "AgentBox is removed from this node"
}

check_node() {
    [ "${SKIP_NODE_CHECKS:-}" = 1 ] && return
    [ "$(uname -m)" = x86_64 ] || die "AgentBox needs an x86_64 node"
    [ -c "$H/dev/kvm" ] || die "no /dev/kvm: use a node with KVM or nested virtualization"
    kernel="$(uname -r)"
    major="${kernel%%.*}"
    minor="${kernel#*.}"
    minor="${minor%%[!0-9]*}"
    [ "$major" -gt 6 ] || { [ "$major" -eq 6 ] && [ "$minor" -ge 8 ]; } ||
        die "Linux 6.8 or newer is needed, this node has $kernel"
    for tool in ip tc; do
        host sh -c "command -v $tool" >/dev/null || die "$tool is missing on the node, install iproute2 (iproute-tc on Amazon Linux)"
    done
}

install_files() {
    stamp="$AGENTBOX_SHA256 $CLH_SHA256 $VIRTIOFSD_SHA256"
    [ "$(cat "$H$DIR/installed" 2>/dev/null || true)" = "$stamp" ] && return
    tmp="$H$DIR/tmp"
    rm -rf "$tmp"
    mkdir -p "$tmp/agentbox" "$H$DIR/bin" "$H$DIR/share"
    fetch "$AGENTBOX_URL" "$AGENTBOX_SHA256" "$tmp/agentbox.tar.gz"
    tar -xzf "$tmp/agentbox.tar.gz" -C "$tmp/agentbox" --strip-components=1
    fetch "$CLH_URL" "$CLH_SHA256" "$tmp/cloud-hypervisor"
    fetch "$VIRTIOFSD_URL" "$VIRTIOFSD_SHA256" "$tmp/virtiofsd.zip"
    unzip -q -o -j "$tmp/virtiofsd.zip" '*/virtiofsd' -d "$tmp"

    # Files are moved into place, as running VMs still use the old ones.
    for bin in agentbox/vmm-sandboxer agentbox/containerd-shim-agentbox-vmm-v2 agentbox/agentbox-ctl \
        cloud-hypervisor virtiofsd; do
        chown 0:0 "$tmp/$bin"
        chmod 0755 "$tmp/$bin"
        mv -f "$tmp/$bin" "$H$DIR/bin/"
    done
    for file in vmlinux.bin agentbox.img config_clh.toml; do
        chown 0:0 "$tmp/agentbox/$file"
        mv -f "$tmp/agentbox/$file" "$H$DIR/share/"
    done
    rm -rf "$H$DIR/share/licenses"
    mv -f "$tmp/agentbox/licenses" "$tmp/agentbox/LICENSE" "$H$DIR/share/"
    rm -rf "$tmp"
    echo "$stamp" > "$H$DIR/installed"
    changed=1
}

install_sandboxer() {
    changed=0
    install_files
    mkdir -p "$H/usr/local/bin"
    ln -sfn "$DIR/bin/containerd-shim-agentbox-vmm-v2" "$H$SHIM"
    ln -sfn "$DIR/bin/agentbox-ctl" "$H$CTL"

    sed -e "s#/usr/local/bin/#$DIR/bin/#" \
        -e "s#/var/lib/agentbox/\(vmlinux.bin\|agentbox.img\)#$DIR/share/\1#" \
        "$H$DIR/share/config_clh.toml" | put "$DIR/config.toml" && changed=1

    put "$UNIT" <<EOF && changed=1
$MARK
[Unit]
Description=AgentBox microVM type sandboxer daemon process
After=network.target
Before=containerd.service

[Service]
Type=notify
WatchdogSec=30s
Restart=on-failure
RestartSec=1s
ExecStart=$DIR/bin/vmm-sandboxer --config $DIR/config.toml --listen /run/vmm-sandboxer.sock --dir /run/agentbox-vmm
ExecReload=/bin/kill -s HUP \$MAINPID
LimitNOFILE=1048576
LimitNPROC=infinity
LimitCORE=infinity
Delegate=yes
KillMode=process

[Install]
WantedBy=multi-user.target
EOF
    if [ "$changed" = 1 ] || ! host systemctl is-active -q agentbox-vmm; then
        log "starting agentbox-vmm"
        host systemctl daemon-reload
        host systemctl enable agentbox-vmm
        host systemctl restart agentbox-vmm # running VMs survive this
    fi
}

configure_containerd() {
    # Left behind when an earlier run stopped before it restarted containerd
    pending="$H$DIR/restart-containerd"
    changed=0
    if [ -f "$pending" ]; then changed=1; fi
    touch "$pending"
    argv="$(containerd_argv)"
    binary="${argv%% *}"
    version="$(host "$binary" --version | sed -n 's/.* v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\)\..*/\1/p')"
    log "containerd is $binary, version $version"
    [ -n "$version" ] || die "can not read the version of $binary"
    if [ "${version%.*}" -lt 2 ] || { [ "${version%.*}" -eq 2 ] && [ "${version#*.}" -lt 4 ]; }; then
        [ "$CONTAINERD_UPGRADE" = true ] || die "containerd 2.4 or newer is needed, this node has $version. Set containerd.upgrade=true to let the chart install it"
        mkdir -p "$H$DIR/tmp"
        fetch "$CONTAINERD_URL" "$CONTAINERD_SHA256" "$H$DIR/tmp/containerd.tar.gz"
        tar -xzf "$H$DIR/tmp/containerd.tar.gz" -C "$H$DIR/tmp" bin/containerd
        chown 0:0 "$H$DIR/tmp/bin/containerd"
        mv -f "$H$DIR/tmp/bin/containerd" "$H$DIR/bin/containerd"
        rm -rf "$H$DIR/tmp"
        binary="$DIR/bin/containerd"
        args="${argv#"${argv%% *}"}"
        put "$OVERRIDE" <<EOF || true
$MARK
[Service]
ExecStart=
ExecStart=$binary$args
EOF
        changed=1
    fi

    apparmor=""
    if [ "$DISABLE_APPARMOR" = true ]; then
        apparmor="[plugins.'io.containerd.cri.v1.runtime']
disable_apparmor = true"
    fi
    put "$DROPIN" <<EOF && changed=1
$MARK
version = 3

$apparmor

[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.agentbox-vmm]
runtime_type = "io.containerd.agentbox-vmm.v2"
sandboxer = "vmm"
io_type = "streaming"

[proxy_plugins.vmm]
type = "sandbox"
address = "/run/vmm-sandboxer.sock"
EOF

    backup="$H$DIR/containerd-config.backup"
    [ -f "$H$CONFIG" ] || echo "version = 3" > "$H$CONFIG"
    cp -p "$H$CONFIG" "$backup"
    if ! host "$binary" --config "$CONFIG" config dump 2>/dev/null | grep -q 'runtimes.agentbox-vmm'; then
        if sed '/^[[:space:]]*\[/,$d' "$H$CONFIG" | grep -q '^[[:space:]]*imports[[:space:]]*='; then
            sed -i "s#^\([[:space:]]*imports[[:space:]]*=[[:space:]]*\[\)#\1\"$DROPIN\", #" "$H$CONFIG"
        else
            sed -i "1i imports = [\"$DROPIN\", ]" "$H$CONFIG"
        fi
        changed=1
    fi
    # Never restart containerd with a configuration that it can not load.
    if ! host "$binary" --config "$CONFIG" config dump 2>/dev/null | grep -q 'runtimes.agentbox-vmm'; then
        cp -p "$backup" "$H$CONFIG"
        rm -f "$H$DROPIN" "$H$OVERRIDE"
        die "containerd does not accept the configuration, it was not changed"
    fi
    if [ "$changed" = 1 ]; then restart_containerd; fi
    rm -f "$pending"
}

[ -d "$H/run/systemd/system" ] || die "the node does not use systemd"
if [ "${ACTION:-install}" = uninstall ]; then
    uninstall
    exit 0
fi
host systemctl cat containerd >/dev/null 2>&1 || die "no containerd service. k3s must use an external containerd, see docs/install-kubernetes.md"
for unit in "$UNIT" /usr/lib/systemd/system/agentbox-vmm.service; do
    if [ -f "$H$unit" ] && ! grep -q "$MARK" "$H$unit"; then
        die "AgentBox was installed by hand on this node ($unit), remove it first"
    fi
done
for file in "$SHIM" "$CTL"; do
    if [ -e "$H$file" ] && [ ! -L "$H$file" ]; then
        die "$file was installed by hand on this node, remove it first"
    fi
done
check_node
install_sandboxer
configure_containerd
log "AgentBox is ready on this node"
