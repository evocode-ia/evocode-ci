#!/usr/bin/env bash
# Teste de isolamento do executor custom: sobe uma VM pelo próprio driver (prepare, run e cleanup, como num job),
# tenta cada destino de dentro dela e destrói a VM. Rode no host, como root:
#
#   sudo infra/gitlab-runner-vm/testar-isolamento.sh BLOQUEADOS LIBERADOS
#
# BLOQUEADOS e LIBERADOS são listas "IP:PORTA" separadas por vírgula. Use endereços reais de cada tipo (o host pela
# bridge e pelo IP público, um contêiner do Docker do host, a tailnet, um vizinho da sub-rede pública, outra VM e o
# IP liberado em outra porta); em LIBERADOS, o que precisa conectar (o IP liberado na 443 e um destino na internet).
# Sai com erro se algum bloqueado conectar ou algum liberado falhar.
set -uo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "erro: rode com sudo." >&2; exit 1; }
BLOQ="${1:?informe os destinos que precisam falhar}"
LIB="${2:?informe os destinos que precisam conectar}"
for d in ${BLOQ//,/ } ${LIB//,/ }; do
  [[ "$d" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]{1,5}$ ]] || { echo "erro: destino inválido: $d" >&2; exit 1; }
done

DRIVER=/opt/evocode-gitlab-vm
export CUSTOM_ENV_CI_JOB_ID="9$(date +%s)"
export SYSTEM_FAILURE_EXIT_CODE=2 BUILD_FAILURE_EXIT_CODE=1
trap '"$DRIVER/cleanup.sh"' EXIT

"$DRIVER/prepare.sh" || { echo "erro: o prepare falhou" >&2; exit 1; }

SCRIPT="$(mktemp)"
cat >"$SCRIPT" <<EOF
falhas=0
tenta() { timeout 4 bash -c "exec 3<>/dev/tcp/\${1%:*}/\${1#*:}" 2>/dev/null; }
for d in ${BLOQ//,/ }; do
  if tenta "\$d"; then echo "VAZOU      \$d"; falhas=\$((falhas+1)); else echo "bloqueado  \$d"; fi
done
for d in ${LIB//,/ }; do
  if tenta "\$d"; then echo "conectou   \$d"; else echo "FALHOU     \$d"; falhas=\$((falhas+1)); fi
done
echo "usuário: \$(id -un); gitlab-runner: \$(gitlab-runner --version 2>/dev/null | awk '/^Version/{print \$2}')"
exit \$falhas
EOF
"$DRIVER/run.sh" "$SCRIPT" teste_isolamento
rc=$?
rm -f "$SCRIPT"
if (( rc == 0 )); then echo "OK: isolamento conferido."; else echo "FALHA: veja as linhas acima." >&2; fi
exit "$rc"
