# AgentBox

AgentBox is a microVM sandbox runtime for containerd and Kubernetes. Each pod runs in its own lightweight [Cloud Hypervisor](https://www.cloudhypervisor.org/) virtual machine.

This repository holds the releases and the installation guides. Get the latest version from the [releases page](https://github.com/nalajala4naresh/agentbox-releases/releases).

## Install

1. [Install AgentBox from a release](docs/install-from-release.md)
2. [Run it on Kubernetes](docs/install-kubernetes.md)

Or install it on the nodes of a Kubernetes cluster with the [Helm chart](https://github.com/nalajala4naresh/agentbox-releases/blob/main/charts/README.md).

You need an x86_64 Linux host with KVM and Linux 6.8 or newer.

## Release files

| File | Content |
|---|---|
| `agentbox-<version>-linux-amd64.tar.gz` | The binaries, the guest kernel and image, the default configuration and the licenses |
| `agentbox-<version>-sources.tar` | Source code of the guest kernel and of the packages in the guest image |
| `SHA256SUMS` | Checksums of the files above |

## License

AgentBox is proprietary software. You may install and run it for evaluation and testing, any other use needs permission. See [LICENSE](LICENSE) for the terms.

AgentBox contains modified code from [Kuasar](https://github.com/kuasar-io/kuasar), Copyright The Kuasar Authors, which is licensed under the Apache License 2.0.

The guest kernel and many packages in the guest image are under the GNU GPL or other licenses. The `licenses` directory in the release tarball has the license texts of all third-party software, and the `sources` file of the same release has their source code.
