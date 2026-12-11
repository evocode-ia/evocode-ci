#!/usr/bin/env bash
# ExecStartPre do gitlab-runner: um job que estava rodando quando o serviço parou não passa pelo cleanup.
# Destrói as VMs gl-runner-NN que sobraram, apaga os discos e libera as posições.
set -uo pipefail
export LIBVIRT_DEFAULT_URI="qemu:///system"
for vm in $(virsh list --all --name | grep -E '^gl-runner-[0-9]{2}$'); do
  virsh destroy "$vm" >/dev/null 2>&1
  virsh undefine "$vm" >/dev/null 2>&1
  rm -f "/var/lib/libvirt/images/$vm.qcow2"
done
rm -rf /run/evocode-gitlab-vm
exit 0
