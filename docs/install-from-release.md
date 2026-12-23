# Installing AgentBox from a release

This guide installs AgentBox on a Linux host from a release tarball, without
building anything and without `make`. Every step is a plain shell command, so
you can see what each file is and where it goes.

When you are done, containerd runs pods as Cloud Hypervisor microVMs:

```
crictl ──CRI──► containerd ──Sandbox API (gRPC)──► vmm-sandboxer ──► cloud-hypervisor (one VM per pod)
                    │                                                     │
                    └──Task API (ttrpc)──► containerd-shim-agentbox-vmm-v2 ──vsock──► vmm-task (inside the VM)
```

Run every command as root, or prefix it with `sudo`.

## 1. Check the host

| Requirement | How to check |
|---|---|
| x86_64 Linux. Releases are built for `linux-amd64` | `uname -m` prints `x86_64` |
| Linux kernel 6.8 or newer, which Cloud Hypervisor v55 needs | `uname -r` |
| KVM is available. On a cloud VM, nested virtualization must be on | `ls -l /dev/kvm` |
| systemd | `systemctl --version` |

Install the tools vmm-sandboxer calls at runtime (Debian/Ubuntu shown):

```shell
apt-get update
apt-get install -y iproute2 e2fsprogs xfsprogs rsync file util-linux curl tar virtiofsd
ln -sf /usr/libexec/virtiofsd /usr/local/bin/virtiofsd
```

`virtiofsd` shares container files with the VM. The link puts it at the path set
in `[hypervisor.virtiofsd]` in `/var/lib/agentbox/config.toml`.

The other tools are used for pod networking (`ip`, `tc`) and for building the disk images
that carry container filesystems into the VM (`mkfs.ext4`, `mkfs.xfs`,
`rsync`, `file`, `blkid`, `mount`).

## 2. Download the release

Pick a release tag from the [releases page](https://github.com/nalajala4naresh/agentbox-releases/releases), then:

```shell
VERSION=vX.Y.Z   # replace with the release tag you want
curl -fLO "https://github.com/nalajala4naresh/agentbox-releases/releases/download/${VERSION}/agentbox-${VERSION}-linux-amd64.tar.gz"
curl -fLO "https://github.com/nalajala4naresh/agentbox-releases/releases/download/${VERSION}/SHA256SUMS"
sha256sum -c --ignore-missing SHA256SUMS
tar -xzf "agentbox-${VERSION}-linux-amd64.tar.gz"
cd "agentbox-${VERSION}-linux-amd64"
ls
```

The tarball holds six files to install, and their licenses in `licenses`:

| File | What it is | Installed to |
|---|---|---|
| `vmm-sandboxer` | The daemon that creates and manages pod VMs. containerd calls it over the Sandbox API | `/usr/local/bin/vmm-sandboxer` |
| `containerd-shim-agentbox-vmm-v2` | The shim. containerd starts one per pod to run containers in the VM | `/usr/local/bin/` |
| `agentbox-ctl` | Diagnostic CLI for sandboxes, templates and the guest debug console | `/usr/local/bin/` |
| `vmlinux.bin` | Guest kernel | `/var/lib/agentbox/vmlinux.bin` |
| `agentbox.img` | Guest root filesystem, with `vmm-task` as its init | `/var/lib/agentbox/agentbox.img` |
| `config_clh.toml` | vmm-sandboxer configuration | `/var/lib/agentbox/config.toml` |

> **Install all six files from the same release.** The shim and the guest image
> (`vmm-task`) must speak the same Task API version. A shim from one release
> with an image from another can fail every container start with
> `containerd.task.v2.Task service does not exist`.

## 3. Install the AgentBox files

```shell
# Binaries
install -m 0755 vmm-sandboxer                   /usr/local/bin/vmm-sandboxer
install -m 0755 containerd-shim-agentbox-vmm-v2 /usr/local/bin/containerd-shim-agentbox-vmm-v2
install -m 0755 agentbox-ctl                    /usr/local/bin/agentbox-ctl

# Guest kernel, guest image and configuration
install -d -m 0750 /var/lib/agentbox
install -m 0640 vmlinux.bin     /var/lib/agentbox/vmlinux.bin
install -m 0640 agentbox.img    /var/lib/agentbox/agentbox.img
install -m 0640 config_clh.toml /var/lib/agentbox/config.toml
```

Do not pass `-m` to `install -d` for shared directories such as
`/usr/local/bin`. It changes the mode of the existing directory and can lock
other users out of it.

The shim's file name matters. containerd finds it from the runtime type
`io.containerd.agentbox-vmm.v2` (step 6) by looking for
`containerd-shim-agentbox-vmm-v2` on its `PATH`.

## 4. Install Cloud Hypervisor v55

```shell
curl -fLo /tmp/cloud-hypervisor \
  https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v55.0/cloud-hypervisor-static
echo "ce7133bf535ed5a4e2a63ea1f26025445a5b1241f73ddfb81ff2fbcb2e803a59  /tmp/cloud-hypervisor" | sha256sum -c -
install -m 0755 /tmp/cloud-hypervisor /usr/local/bin/cloud-hypervisor
cloud-hypervisor --version
```

The path must match `[hypervisor] path` in `/var/lib/agentbox/config.toml`
(default `/usr/local/bin/cloud-hypervisor`).

## 5. Run vmm-sandboxer as a service

Create its options file and systemd unit:

```shell
mkdir -p /etc/sysconfig
cat > /etc/sysconfig/agentbox-vmm <<'EOF'
# vmm-sandboxer command options
OPTIONS='--listen /run/vmm-sandboxer.sock --dir /run/agentbox-vmm'
EOF

cat > /etc/systemd/system/agentbox-vmm.service <<'EOF'
[Unit]
Description=AgentBox microVM type sandboxer daemon process
After=network.target

[Service]
Type=notify
WatchdogSec=30s
Restart=on-failure
RestartSec=1s
EnvironmentFile=-/etc/sysconfig/agentbox-vmm
ExecStart=/usr/local/bin/vmm-sandboxer $OPTIONS
ExecReload=/bin/kill -s HUP $MAINPID
LimitNOFILE=1048576
LimitNPROC=infinity
LimitCORE=infinity
Delegate=yes
KillMode=process

[Install]
WantedBy=multi-user.target
EOF
```

| Option | Meaning |
|---|---|
| `--listen /run/vmm-sandboxer.sock` | The socket containerd connects to. It must match `address` in containerd's config (step 6) |
| `--dir /run/agentbox-vmm` | One working directory per pod VM |
| `--config` | Not set here. The default is `/var/lib/agentbox/config.toml` |

`KillMode=process` lets running VMs survive a restart of vmm-sandboxer, which
reattaches to them when it starts again.

## 6. Install containerd 2.4 and configure it for AgentBox

AgentBox needs the official containerd **2.4** release, which supports
external sandbox controllers.

```shell
CONTAINERD_VERSION=2.4.3
cd /tmp
curl -fLO "https://github.com/containerd/containerd/releases/download/v${CONTAINERD_VERSION}/containerd-${CONTAINERD_VERSION}-linux-amd64.tar.gz"
curl -fLO "https://github.com/containerd/containerd/releases/download/v${CONTAINERD_VERSION}/containerd-${CONTAINERD_VERSION}-linux-amd64.tar.gz.sha256sum"
sha256sum -c "containerd-${CONTAINERD_VERSION}-linux-amd64.tar.gz.sha256sum"
tar -C /usr/local -xzf "containerd-${CONTAINERD_VERSION}-linux-amd64.tar.gz"   # installs /usr/local/bin/containerd*
```

If containerd from a distribution package is already installed, stop and
disable it first (`systemctl disable --now containerd`), so that only the
2.4 binary runs.

Configure containerd:

```shell
mkdir -p /etc/containerd
cat > /etc/containerd/config.toml <<'EOF'
version = 3

[plugins.'io.containerd.cri.v1.runtime']
disable_apparmor = true

# The "agentbox-vmm" runtime: pods are VMs managed by vmm-sandboxer,
# containers run through containerd-shim-agentbox-vmm-v2.
[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.agentbox-vmm]
runtime_type = "io.containerd.agentbox-vmm.v2"
sandboxer = "vmm"
io_type = "streaming"

# Registers vmm-sandboxer as the sandbox controller named "vmm".
[proxy_plugins.vmm]
type = "sandbox"
address = "/run/vmm-sandboxer.sock"
EOF
```

| Setting | Meaning |
|---|---|
| `runtime_type = "io.containerd.agentbox-vmm.v2"` | Makes containerd start `containerd-shim-agentbox-vmm-v2` for containers |
| `sandboxer = "vmm"` | Pod (VM) lifecycle goes to the proxy plugin named `vmm` |
| `io_type = "streaming"` | Container stdio is streamed directly between containerd and the guest. Needs a guest image newer than v0.3.4; remove this line for older releases, or container output breaks |
| `[proxy_plugins.vmm]` | That plugin is vmm-sandboxer, at the socket from step 5 |

Create a systemd unit for containerd. The containerd tarball does not
include one:

```shell
cat > /etc/systemd/system/containerd.service <<'EOF'
[Unit]
Description=containerd container runtime
Documentation=https://containerd.io
After=network.target local-fs.target agentbox-vmm.service

[Service]
ExecStartPre=-/sbin/modprobe overlay
ExecStart=/usr/local/bin/containerd
Type=notify
Delegate=yes
KillMode=process
Restart=always
RestartSec=5
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
OOMScoreAdjust=-999

[Install]
WantedBy=multi-user.target
EOF
```

## 7. Install crictl

```shell
CRICTL_VERSION=v1.30.0
curl -fLO "https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-amd64.tar.gz"
echo "3dd03954565808eaeb3a7ffc0e8cb7886a64a9aa94b2bfdfbdc6e2ed94842e49  crictl-${CRICTL_VERSION}-linux-amd64.tar.gz" | sha256sum -c -
tar -C /usr/local/bin -xzf "crictl-${CRICTL_VERSION}-linux-amd64.tar.gz"

cat > /etc/crictl.yaml <<'EOF'
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
timeout: 30
EOF
```

## 8. Start the services

Start vmm-sandboxer first, so its socket exists when containerd needs it:

```shell
systemctl daemon-reload
systemctl enable --now agentbox-vmm
systemctl enable --now containerd

systemctl is-active agentbox-vmm containerd   # both should print "active"
ls -l /run/vmm-sandboxer.sock                 # created by vmm-sandboxer
crictl info > /dev/null && echo "containerd CRI is up"
```

## 9. Run a test pod

This pod uses the host network, so no CNI setup is needed.

```shell
mkdir -p ~/agentbox-test && cd ~/agentbox-test

cat > pod.json <<'EOF'
{
  "metadata": { "name": "agentbox-test", "namespace": "default", "uid": "agentbox-test-uid-1", "attempt": 1 },
  "log_directory": "/tmp/agentbox-test",
  "linux": { "security_context": { "namespace_options": { "network": 2, "pid": 1 } } }
}
EOF

cat > container.json <<'EOF'
{
  "metadata": { "name": "ubuntu" },
  "image": { "image": "docker.io/library/ubuntu:latest" },
  "command": ["/bin/sh", "-c", "while true; do date; sleep 1; done"],
  "log_path": "ubuntu.log",
  "linux": { "security_context": { "namespace_options": { "network": 2, "pid": 1 } } }
}
EOF

crictl pull docker.io/library/ubuntu:latest
POD=$(crictl runp --runtime=agentbox-vmm pod.json)            # boots the VM
CTR=$(crictl create "$POD" container.json pod.json)
crictl start "$CTR"

crictl ps --pod "$POD"                                        # STATE: Running
crictl logs --tail 3 "$CTR"                                   # the date, once per second
crictl exec "$CTR" uname -r                                   # the guest kernel version, not the host's
```

Clean up:

```shell
crictl stop "$CTR" && crictl rm "$CTR"
crictl stopp "$POD" && crictl rmp "$POD"
```

To use AgentBox from Kubernetes, continue with
[Running AgentBox on Kubernetes](install-kubernetes.md).

## Troubleshooting

All pod VM activity is logged by vmm-sandboxer, including Cloud Hypervisor's
own output:

```shell
journalctl -u agentbox-vmm -f
journalctl -u containerd -f
```

| Symptom | Likely cause |
|---|---|
| `runp` fails with `timeout connect client, No such file or directory` | Cloud Hypervisor exited at start. Look for its error chain in `journalctl -u agentbox-vmm`. Common causes: no `/dev/kvm`, host kernel older than 6.8, or a missing `vmlinux.bin`/`agentbox.img` |
| `runp` takes ~15 s longer than usual, and the log shows `restore failed`, then `cold-starting` | An environment snapshot restore failed and the sandboxer fell back to a fresh boot. To skip restores, set `enable_environment_restore = false` and `enable_warmfork_restore = false` in `/var/lib/agentbox/config.toml`, then `systemctl restart agentbox-vmm` |
| `crictl start` fails with `containerd.task.vN.Task service does not exist` | The shim and `agentbox.img` come from different releases. Reinstall both from the same tarball |
| `crictl` or `containerd` "not found" as a non-root user | `/usr/local/bin` lost its read/execute permission for other users. Run `chmod 755 /usr/local/bin` |

## Snapshot restore

The default storage mode, `container_storage_backend = "virtiofs"`, does not
support snapshot restore. To use it, set `container_storage_backend =
"virtio-blk"` and turn on the `enable_*_restore` options you need in
`/var/lib/agentbox/config.toml`, then run `systemctl restart agentbox-vmm`.
Kubernetes pods do not start in `virtio-blk` mode yet.

## Upgrading

Install the new release's files over the old ones (step 3), then:

```shell
systemctl restart agentbox-vmm
```

- **Shim:** containerd starts a fresh shim for each new pod, so a new shim
  binary takes effect for new pods without restarting anything.
- **Guest kernel and image:** only VMs booted after the upgrade use the new
  ones. Recreate pods to pick them up.
- **Template pool:** snapshots in `/var/lib/agentbox/pool` were taken with the
  old kernel and image. Clear the pool after upgrading either of them.

## Uninstalling

```shell
systemctl disable --now containerd agentbox-vmm
rm -f /etc/systemd/system/agentbox-vmm.service /etc/systemd/system/containerd.service
rm -f /etc/sysconfig/agentbox-vmm /etc/containerd/config.toml /etc/crictl.yaml
rm -f /usr/local/bin/{vmm-sandboxer,containerd-shim-agentbox-vmm-v2,agentbox-ctl,cloud-hypervisor,crictl}
rm -rf /var/lib/agentbox /run/agentbox-vmm
systemctl daemon-reload
```

This leaves the containerd binaries in `/usr/local/bin` and containerd's data
in `/var/lib/containerd`. Remove them too if you are not keeping containerd.
