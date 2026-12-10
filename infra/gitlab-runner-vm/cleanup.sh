#!/usr/bin/env bash
# cleanup_exec: destrói a VM, apaga o disco e libera a posição. Roda até quando o prepare falhou.
set -uo pipefail
AQUI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=base.sh
source "$AQUI/base.sh"

posicao_do_job || exit 0

for _ in $(seq 1 60); do
  virsh destroy "$VM" >/dev/null 2>&1
  virsh domstate "$VM" >/dev/null 2>&1 || break
  sleep 1
done
if virsh domstate "$VM" >/dev/null 2>&1; then
  echo "erro: $VM não foi destruída; a posição fica presa até o próximo início do serviço." >&2
  exit "$SYS_FALHA"
fi
rm -f "$DISCO"
rm -rf "$ESTADO/posicao-$N"
rm -f "$ESTADO/job-$JOB"
