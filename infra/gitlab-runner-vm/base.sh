#!/usr/bin/env bash
# Base do executor custom do GitLab Runner: cada job roda em uma VM nova, criada da mesma imagem-base dos runners do
# Actions (ci-runner-base.qcow2) e descartada no cleanup. Modelo: docs/executors/custom_examples/libvirt.md do Runner.
#
# Lido por prepare.sh, run.sh e cleanup.sh, que o runner chama como root (o serviço gitlab-runner roda como root).
# Reaproveita a rede ci-runners, o firewall ci-runner-firewall e a amarração IP/MAC por porta: cada VM ocupa uma
# posição de 1 a 10 da mesma tabela do ciclo do Actions. As posições do GitLab ficam em GL_VM_POSICOES; o prepare
# recusa uma posição cujo ci-runner@N esteja habilitado, para os dois nunca disputarem a mesma VM.

export LIBVIRT_DEFAULT_URI="qemu:///system"

ETC=/etc/evocode-ci
DIR=/var/lib/libvirt/images
BASE_IMG="$DIR/ci-runner-base.qcow2"
REDE="${CI_VM_NETWORK:-ci-runners}"
ESTADO=/run/evocode-gitlab-vm
# shellcheck disable=SC1091
[[ -r "$ETC/gitlab-vm.env" ]] && source "$ETC/gitlab-vm.env"
POSICOES="${GL_VM_POSICOES:-7 8 9 10}"
VCPUS="${GL_VM_VCPUS:-12}"
RAM_MB="${GL_VM_RAM_MB:-10240}"

SYS_FALHA="${SYSTEM_FAILURE_EXIT_CODE:-1}"
BUILD_FALHA="${BUILD_FAILURE_EXIT_CODE:-1}"

JOB="${CUSTOM_ENV_CI_JOB_ID:-}"
if [[ ! "$JOB" =~ ^[0-9]+$ ]]; then
  echo "erro: CI_JOB_ID ausente ou inválido" >&2
  exit "$SYS_FALHA"
fi

SSH_OPTS=(-i "$ETC/vm_ed25519" -o BatchMode=yes -o StrictHostKeyChecking=yes
  -o UserKnownHostsFile="$ETC/vm_known_hosts" -o ConnectTimeout=5
  -o ServerAliveInterval=30 -o ServerAliveCountMax=6)

# Variáveis de uma posição: mesma conta do ciclo-runner.sh (porta civmNN, MAC e IP .9+N).
vars_posicao() {
  N="$1"
  VM="$(printf 'gl-runner-%02d' "$N")"
  PORTA="$(printf 'civm%02d' "$N")"
  FIM=$(( 9 + N ))
  IP="10.77.0.$FIM"
  MAC="$(printf '52:54:00:77:00:%02d' "$FIM")"
  DISCO="$DIR/$VM.qcow2"
}

# Posição que o prepare reservou para este job.
posicao_do_job() {
  local n
  n="$(cat "$ESTADO/job-$JOB" 2>/dev/null)"
  [[ "$n" =~ ^([1-9]|10)$ ]] || return 1
  vars_posicao "$n"
}

firewall_ok() {
  nft list chain inet ci_vm passagem >/dev/null 2>&1 && nft list chain bridge ci_vm_l2 entrada >/dev/null 2>&1
}

vm_ssh() {
  ssh "${SSH_OPTS[@]}" "ci@$IP" "$@"
}
