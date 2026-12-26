# Running AgentBox on Kubernetes

This guide makes AgentBox available to a Kubernetes cluster. Pods that set
`runtimeClassName: agentbox-vmm` then run in their own microVM. All other pods keep using
the default runtime.

It was tested on a single-node k3s v1.37 cluster with containerd 2.4 and cgroup v2.

There are two ways to install it:

- [With Helm](#install-with-helm), for clusters whose nodes run containerd as a service, such
  as kubeadm. This is the easier way.
- [By hand](#install-by-hand), one node at a time.

Do not mix them on the same node. The chart stops on nodes where AgentBox was installed by
hand.

## Install with Helm

The nodes need:

- x86_64, Linux 6.8 or newer, `/dev/kvm`, systemd and cgroup v2
- `ip` and `tc` (package `iproute2`, on Amazon Linux also `iproute-tc`)
- containerd 2.4 or newer, running as the systemd service `containerd`
- access to github.com, gitlab.com and docker.io

Label the nodes that should run AgentBox pods, then install the
[chart](https://github.com/nalajala4naresh/agentbox-releases/blob/main/charts/README.md):

```shell
kubectl label node <node> agentbox.io/runtime=true

helm install agentbox oci://ghcr.io/nalajala4naresh/charts/agentbox -n agentbox --create-namespace
kubectl -n agentbox rollout status daemonset/agentbox-installer
```

On every labelled node, this installs AgentBox to `/opt/agentbox`, starts `vmm-sandboxer` as a
service and adds the runtime to containerd. It also creates the RuntimeClass `agentbox-vmm`,
which only schedules pods to the labelled nodes. containerd is restarted once, and running
containers keep running.

If a node does not become ready, the log of the installer says why:

```shell
kubectl -n agentbox logs daemonset/agentbox-installer -c install
```

Continue with [a test pod](#run-a-test-pod).

### Settings

| Value | Default | Meaning |
|---|---|---|
| `containerd.upgrade` | `false` | Install containerd 2.4 on nodes that have an older version. It goes to `/opt/agentbox/bin`, and the `containerd` service is changed to run it. The old one is not overwritten. When `false`, the installer stops on such nodes |
| `containerd.disableAppArmor` | `true` | Turns AppArmor off in containerd, for **all** pods on the node. AgentBox has only been tested with `true` |
| `runtimeClass.overhead` | `128Mi`, `250m` | See [why the overhead matters](#why-the-overhead-matters) |
| `nodeSelector` | `agentbox.io/runtime: "true"` | The nodes to install AgentBox on |
| `tolerations` | none | For the installer and all AgentBox pods |

### k3s

k3s runs its own containerd, which the chart can not configure. Before you install the chart:

1. Install containerd as a service with
   [step 6 of the installation guide](install-from-release.md#6-install-containerd-24-and-configure-it-for-agentbox),
   but put only `version = 3` in `/etc/containerd/config.toml`, and start it with
   `systemctl enable --now containerd`. The chart adds the AgentBox runtime. The nodes also
   need `runc`.
2. Point k3s to it, see [step 2](#2-make-kubelet-use-that-containerd) below.

### Upgrade

Every version of the chart installs one AgentBox release:

```shell
helm upgrade agentbox oci://ghcr.io/nalajala4naresh/charts/agentbox -n agentbox --reset-then-reuse-values
```

Running VMs are not stopped. Recreate the pods to move them to the new guest kernel and image.
Do not use `--reuse-values` for this, it keeps the downloads of the old version.

### Uninstall

Delete the pods that use AgentBox. Then remove it from the nodes before you remove the chart,
as `helm uninstall` alone leaves AgentBox on the nodes:

```shell
helm upgrade agentbox oci://ghcr.io/nalajala4naresh/charts/agentbox -n agentbox --reuse-values --set uninstall=true
kubectl -n agentbox rollout status daemonset/agentbox-installer
helm uninstall agentbox -n agentbox
```

## Install by hand

### 1. Prepare the nodes

On every node that should run AgentBox pods, follow
[Installing AgentBox from a release](install-from-release.md), steps 1 to 8. That installs
AgentBox, containerd 2.4 and the containerd configuration for the `agentbox-vmm` runtime.

Two things matter in particular for Kubernetes:

- **Use AgentBox v0.3.7 or newer.** Older releases ignore pod resource limits on cgroup v2
  hosts, and Kubernetes 1.35 and newer only start on cgroup v2 by default.
- **Keep `container_storage_backend = "virtiofs"`** in `/var/lib/agentbox/config.toml`. It is
  the default. Kubernetes pods do not start in `virtio-blk` mode yet.

Pods that do not use AgentBox, such as CoreDNS, also need `runc` on the node.

### 2. Make kubelet use that containerd

**Existing cluster whose nodes already run containerd as a service** (for example kubeadm):
there is nothing to change in kubelet. Merge the AgentBox runtime into the existing
`/etc/containerd/config.toml` instead of replacing the file, then restart containerd.

**k3s** starts its own containerd, which does not know AgentBox. Point it to the one from
step 1. The example below creates a single-node cluster with a simple bridge network. A
cluster with several nodes needs a CNI plugin that connects them.

Install the CNI plugins and a network configuration:

```shell
CNI_VERSION=v1.6.2
cd /tmp
curl -fLO "https://github.com/containernetworking/plugins/releases/download/${CNI_VERSION}/cni-plugins-linux-amd64-${CNI_VERSION}.tgz"
curl -fLO "https://github.com/containernetworking/plugins/releases/download/${CNI_VERSION}/cni-plugins-linux-amd64-${CNI_VERSION}.tgz.sha256"
sha256sum -c "cni-plugins-linux-amd64-${CNI_VERSION}.tgz.sha256"
mkdir -p /opt/cni/bin /etc/cni/net.d
tar -C /opt/cni/bin -xzf "cni-plugins-linux-amd64-${CNI_VERSION}.tgz"

cat > /etc/cni/net.d/10-agentbox.conflist <<'EOF'
{
  "cniVersion": "1.0.0",
  "name": "agentbox-net",
  "plugins": [
    {
      "type": "bridge",
      "bridge": "cni0",
      "isGateway": true,
      "ipMasq": true,
      "ipam": {
        "type": "host-local",
        "ranges": [[{ "subnet": "10.88.0.0/16" }]],
        "routes": [{ "dst": "0.0.0.0/0" }]
      }
    },
    { "type": "portmap", "capabilities": { "portMappings": true } }
  ]
}
EOF
```

Install k3s. `--cluster-cidr` must match the subnet above:

```shell
curl -sfL https://get.k3s.io | sh -s - server \
  --container-runtime-endpoint unix:///run/containerd/containerd.sock \
  --flannel-backend=none \
  --disable-network-policy \
  --cluster-cidr=10.88.0.0/16

k3s kubectl get nodes   # STATUS: Ready
```

The commands below use `kubectl`. With k3s, run `k3s kubectl` instead or set
`KUBECONFIG=/etc/rancher/k3s/k3s.yaml`.

### 3. Create the RuntimeClass

```shell
cat > agentbox-runtimeclass.yaml <<'EOF'
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: agentbox-vmm
# The name of the runtime in /etc/containerd/config.toml
handler: agentbox-vmm
# What the VM needs on the host in addition to the containers
overhead:
  podFixed:
    memory: "128Mi"
    cpu: "250m"
EOF

kubectl apply -f agentbox-runtimeclass.yaml
```

If only some nodes have AgentBox, label them and restrict the RuntimeClass to them.
Otherwise pods can be scheduled to nodes where they can not start:

```shell
kubectl label node <node> agentbox.io/runtime=true
```

```yaml
# add to the RuntimeClass
scheduling:
  nodeSelector:
    agentbox.io/runtime: "true"
```

## Why the overhead matters

A pod's memory limit on the host covers the memory of the VM **and** the processes that run
it, Cloud Hypervisor and virtiofsd. The VM gets as much memory as the containers may use, so
without an overhead nothing is left for those processes. A pod that uses all of its memory
can then be OOM-killed by the host.

Kubernetes adds the overhead to every new pod that uses the RuntimeClass. For a pod with
limits of 512Mi and 1 CPU:

| | Without overhead | With overhead |
|---|---|---|
| Memory of the VM | 512Mi | 512Mi |
| Memory limit on the host | 512Mi | 640Mi |
| CPU limit of the vCPUs | 1 | 1 |
| CPU limit of Cloud Hypervisor and virtiofsd | only the pod's limit | 0.25 |
| CPU limit on the host | 1 | 1.25 |

A pod without a memory or CPU limit gets no such limit on the host, and the overhead does not
become one. The size of its VM still bounds what it can use: `memory_in_mb` and `vcpus` in
`/var/lib/agentbox/config.toml`, by default 1 GiB and 1 vCPU. Set limits for pods that need
more.

The scheduler and resource quotas count the overhead too. The values above are a starting
point. Raise `cpu` if workloads with a lot of file access are slow, as virtiofsd serves
their files, and `memory` if pods are OOM-killed. You can change the RuntimeClass at any
time, but pods that already exist keep the overhead they were created with.

## Run a test pod

```shell
cat > agentbox-test-pod.yaml <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: agentbox-test
spec:
  runtimeClassName: agentbox-vmm
  containers:
  - name: busybox
    image: docker.io/library/busybox:1.36.1
    command: ["sh", "-c", "echo hello from a microVM; sleep 3600"]
    resources:
      limits:
        cpu: "1"
        memory: 512Mi
EOF

kubectl apply -f agentbox-test-pod.yaml
kubectl wait --for=condition=Ready pod/agentbox-test --timeout=90s

kubectl logs agentbox-test                                 # hello from a microVM
kubectl exec agentbox-test -- uname -r                     # the guest kernel, not the host's
kubectl get pod agentbox-test -o jsonpath='{.spec.overhead}{"\n"}'   # the overhead of the RuntimeClass
```

On a node with cgroup v2, check the limit of the whole VM. With the default overhead it is
671088640, which is 640Mi:

```shell
POD=$(crictl pods --name agentbox-test --state ready -q)
cat $(find /sys/fs/cgroup -type d -name "$POD")/memory.max
```

Clean up:

```shell
kubectl delete pod agentbox-test
```

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Pod stays in `ContainerCreating`, with `no runtime for "agentbox-vmm" is configured` in `kubectl describe pod` | kubelet uses a containerd without the AgentBox configuration. With Helm, check that the node has the label and that the installer pod on it is ready. By hand, check step 2, and restart containerd after changing its configuration |
| Pod is rejected with `RuntimeClass "agentbox-vmm" not found` | The RuntimeClass is missing. Install the Helm chart, or create it with step 3 |
| Containers are `OOMKilled`, or the whole pod restarts under memory pressure | Raise the memory limit of the containers, or the memory overhead of the RuntimeClass |
| Pods start, but have no resource limits on the host | AgentBox is older than v0.3.7 on a cgroup v2 host. Upgrade, then recreate the pods |

For problems with starting the VM, see the
[troubleshooting section](install-from-release.md#troubleshooting) of the installation guide.
