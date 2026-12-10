#!/usr/bin/env bash
# run_exec: manda o script de cada etapa para a VM pela entrada padrão e roda como o usuário runner
# (sudo sem senha e grupo docker, como no ciclo do Actions). $1 = script, $2 = nome da etapa.
set -uo pipefail
AQUI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=base.sh
source "$AQUI/base.sh"

posicao_do_job || { echo "erro: job $JOB sem VM reservada" >&2; exit "$SYS_FALHA"; }
if ! firewall_ok; then
  echo "erro: as tabelas de isolamento sumiram; o job para aqui." >&2
  exit "$SYS_FALHA"
fi

vm_ssh 'cd / && exec sudo -u runner -H /bin/bash' <"$1"
rc=$?
if (( rc == 255 )); then
  # 255 é do próprio ssh: a VM caiu ou a conexão sumiu, não o script do job.
  echo "erro: conexão com $VM perdida na etapa ${2:-?}" >&2
  exit "$SYS_FALHA"
fi
(( rc == 0 )) || exit "$BUILD_FALHA"
