#!/usr/bin/env bash
# Phase 0: install the hypervisor stack on the physical host (needs sudo once).
source "$(dirname "$0")/../lib/common.sh"

log "Checking hardware virtualisation"
grep -Eq '(vmx|svm)' /proc/cpuinfo || die "CPU has no VT-x/AMD-V"
for m in kvm_intel kvm_amd; do
  f=/sys/module/$m/parameters/nested
  [[ -r $f ]] && log "$m nested virtualisation: $(cat "$f")"
done

log "Installing KVM / libvirt / cloud-image tooling"
sudo apt-get update
sudo apt-get install -y \
  qemu-system-x86 qemu-utils \
  libvirt-daemon-system libvirt-clients \
  virtinst libosinfo-bin \
  cloud-image-utils \
  curl jq

sudo systemctl enable --now libvirtd
sudo usermod -aG libvirt,kvm "$USER"

ok "Host dependencies installed."
if ! id -nG | grep -qw libvirt; then
  warn "You were just added to the 'libvirt' group. Log out/in (or run 'newgrp libvirt') before the next step."
fi
