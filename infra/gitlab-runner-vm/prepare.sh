#!/usr/bin/env bash
# prepare_exec: reserva uma posição, cria a VM do zero sobre a imagem-base e espera o SSH.
set -uo pipefail
umask 077
AQUI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=base.sh
source "$AQUI/base.sh"

if ! firewall_ok; then
  echo "erro: sem as tabelas de isolamento (ci_vm, ci_vm_l2); a VM não sobe." >&2
  exit "$SYS_FALHA"
fi

install -d -m 700 "$ESTADO"

# Reserva atômica (mkdir). Posição com ci-runner@N habilitado é do Actions: nunca a mesma VM para os dois.
reservada=""
for n in $POSICOES; do
  if systemctl is-enabled --quiet "ci-runner@$n" 2>/dev/null || systemctl is-active --quiet "ci-runner@$n" 2>/dev/null; then
    continue
  fi
  if mkdir "$ESTADO/posicao-$n" 2>/dev/null; then
    echo "$JOB" >"$ESTADO/posicao-$n/job"
    echo "$n" >"$ESTADO/job-$JOB"
    reservada="$n"
    break
  fi
done
if [[ -z "$reservada" ]]; then
  echo "erro: nenhuma posição livre em: $POSICOES" >&2
  exit "$SYS_FALHA"
fi
vars_posicao "$reservada"
echo "VM $VM ($IP) para o job $JOB" >&2

# Sobra de um job anterior que não passou pelo cleanup.
virsh destroy "$VM" >/dev/null 2>&1
rm -f "$DISCO"
qemu-img create -q -f qcow2 -F qcow2 -b "$BASE_IMG" "$DISCO" || exit "$SYS_FALHA"

# Domínio transitório: some sozinho no destroy. disable=svm, como no ciclo: sem virtualização aninhada.
XML="$(mktemp)"
trap 'rm -f "$XML"' EXIT
virt-install --print-xml --name "$VM" --osinfo ubuntu24.04 --vcpus "$VCPUS" --memory "$RAM_MB" \
  --cpu host-passthrough,disable=svm --disk "path=$DISCO,bus=virtio,discard=unmap" --import \
  --network "network=$REDE,model=virtio,mac=$MAC,target.dev=$PORTA" --graphics none \
  --console pty,target_type=serial --noautoconsole >"$XML" || exit "$SYS_FALHA"
if ! virsh create "$XML" >/dev/null; then
  echo "erro: não consegui iniciar $VM" >&2
  exit "$SYS_FALHA"
fi

for _ in $(seq 1 100); do
  if vm_ssh true 2>/dev/null; then
    # Artefatos e cache saem pelo próprio gitlab-runner, dentro da VM: vai a mesma versão do host.
    if ! vm_ssh 'sudo install -m 755 /dev/stdin /usr/local/bin/gitlab-runner' </usr/bin/gitlab-runner; then
      echo "erro: não consegui copiar o gitlab-runner para $VM" >&2
      exit "$SYS_FALHA"
    fi
    exit 0
  fi
  sleep 3
done
echo "erro: $VM não respondeu ao SSH em 5 minutos" >&2
exit "$SYS_FALHA"
