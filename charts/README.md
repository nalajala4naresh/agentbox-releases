# AgentBox Helm chart

Installs AgentBox on Kubernetes nodes and creates the RuntimeClass `agentbox-vmm`.

The nodes need x86_64, Linux 6.8 or newer, `/dev/kvm`, systemd, cgroup v2, `ip` and `tc`,
access to github.com and gitlab.com, and containerd 2.4 or newer running as the `containerd`
service. k3s has to be set up with an [external containerd](../docs/install-kubernetes.md).

## Install

```shell
kubectl label node <node> agentbox.io/runtime=true

helm repo add agentbox https://raw.githubusercontent.com/nalajala4naresh/agentbox-releases/main/charts
helm install agentbox agentbox/agentbox -n agentbox --create-namespace
kubectl -n agentbox rollout status daemonset/agentbox-installer
```

The installer restarts containerd on the node once. Running containers keep running.

If the nodes have an older containerd, add `--set containerd.upgrade=true`. The chart then
installs containerd 2.4 next to the existing one and makes the service use it.

Run a pod in a microVM by setting `runtimeClassName: agentbox-vmm` in its spec.

All settings are in [values.yaml](agentbox/values.yaml). `containerd.disableAppArmor` is on by
default and turns AppArmor off for all pods on the node.

## Uninstall

Delete the pods that use AgentBox, then:

```shell
helm upgrade agentbox agentbox/agentbox -n agentbox --reuse-values --set uninstall=true
kubectl -n agentbox rollout status daemonset/agentbox-installer
helm uninstall agentbox -n agentbox
```

Only running `helm uninstall` leaves AgentBox installed on the nodes.
