How to use it:

Fedora: ./homecloud.sh control-plane. It installs everything, sets up the Fedora firewall and SELinux for k3s, and prints a Tailscale login link. When it finishes, kubectl get nodes works.
//
Workers need a reusable Tailscale auth key. Create one in the Tailscale admin console, then run ./homecloud.sh join-script --tailscale-authkey tskey-auth-….
//
Worker VM on the PC: ./homecloud.sh vm create worker-1. It creates a KVM virtual machine with Ubuntu 24.04, which joins the cluster by itself in a few minutes.
//
Mac: ./homecloud.sh client, then ./homecloud.sh fetch you@fedora-pc, then ./homecloud.sh vm create mac-worker-1.
//
Cloud worker (Magalu Cloud, AWS, etc.): paste ~/.homecloud/join-worker.sh as the new VM's user-data. It's about 10 KB, so it fits AWS's 16 KB limit.