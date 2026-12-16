#!/bin/bash
# Alarme de disco das máquinas de dev e CI da casa (Linux e macOS).
# 75% = aviso, 85% = acionável: vira issue confidencial no engineering (gitlab.evocode.cloud), atribuída ao dono.
# Roda a cada 15 min (systemd timer ou launchd). Uma issue aberta por máquina: comenta quando o nível sobe ou desce
# e, acima de 85%, uma vez por dia; volta a aviso abaixo de 80% e fecha quando o disco volta abaixo de 70%. Se a
# medida ou a chamada à API falha, o estado não avança e a próxima rodada tenta de novo.
set -uo pipefail
MAQUINA="${MAQUINA:-$(hostname -s)}"
MONTAGEM="${MONTAGEM:-/}"
GITLAB="${GITLAB:-https://gitlab.evocode.cloud/api/v4}"
PROJETO="${PROJETO:-107}" # evocode-ia/plataforma/engineering
DONO="${DONO:-7}"         # elizandropacheco
TOKEN_ARQ="${TOKEN_ARQ:-/etc/alarme-disco/token}"
ESTADO="${ESTADO:-/var/lib/alarme-disco/estado}"
LIMPEZA="${LIMPEZA:-}" # onde estão a rotina de limpeza e o log desta máquina; entra no texto da issue
AVISO=75 ACAO=85 NORMAL=70 ACAO_SAI=80

[[ -r $TOKEN_ARQ ]] || { echo "alarme-disco: sem token em $TOKEN_ARQ" >&2; exit 1; }
mkdir -p "$(dirname "$ESTADO")"
cab=$(mktemp)
trap 'rm -f "$cab"' EXIT
chmod 600 "$cab"
printf 'PRIVATE-TOKEN: %s\n' "$(tr -d '[:space:]' <"$TOKEN_ARQ")" >"$cab" # fora da linha de comando (ps)

nivel_ant=0 iid=- ultimo=0
[[ -r $ESTADO ]] && read -r nivel_ant iid ultimo <"$ESTADO"
[[ $iid == - ]] && iid=""

pct=$(df -P "$MONTAGEM" | awk 'NR==2 {sub("%", "", $5); print $5}')
# Sem número, o (( )) leria 0 e fecharia a issue: falha de medida não mexe no estado.
[[ $pct =~ ^[0-9]+$ ]] || { echo "alarme-disco: não consegui medir $MONTAGEM (df devolveu '$pct')" >&2; exit 1; }
resumo=$(df -h "$MONTAGEM" | tail -1)
if ((pct >= ACAO || (pct >= ACAO_SAI && nivel_ant == ACAO))); then nivel=$ACAO # histerese: só sai abaixo de 80%
elif ((pct >= AVISO)); then nivel=$AVISO
elif ((pct >= NORMAL && nivel_ant > 0)); then nivel=$AVISO # histerese: só normaliza abaixo de 70%
else nivel=0; fi

api() { curl -sS --fail-with-body --max-time 30 -H "@$cab" "$@"; }
# 0 = aberta; 1 = sem issue ou fechada; 2 = falha da API, que não pode passar por "fechada".
aberta() {
  local resp
  [[ -n $iid ]] || return 1
  resp=$(api "$GITLAB/projects/$PROJETO/issues/$iid") || return 2
  grep -q '"state":"opened"' <<<"$resp"
}
comenta() { api -X POST "$GITLAB/projects/$PROJETO/issues/$iid/notes" --data-urlencode "body=$1" >/dev/null; }
rotula() { api -X PUT "$GITLAB/projects/$PROJETO/issues/$iid" --data-urlencode "add_labels=$1" >/dev/null; }
desrotula() { api -X PUT "$GITLAB/projects/$PROJETO/issues/$iid" --data-urlencode "remove_labels=$1" >/dev/null; }
# Issue fechada não carrega etiqueta de etapa (regra do dono, 16/12/2026): tira no mesmo ato.
fecha() { api -X PUT "$GITLAB/projects/$PROJETO/issues/$iid" -d state_event=close --data-urlencode "remove_labels=Em andamento,Em validação,Bloqueado" >/dev/null; }
abre() {
  local resp
  resp=$(api -X POST "$GITLAB/projects/$PROJETO/issues" \
    --data-urlencode "title=Alarme de disco: $MAQUINA" --data-urlencode "description=$1" \
    -d confidential=true -d "assignee_ids=$DONO" --data-urlencode "labels=$2") || return 1
  iid=$(grep -o '"iid":[0-9]*' <<<"$resp" | head -1 | cut -d: -f2)
  [[ -n $iid ]]
}
texto() {
  printf '%s: `%s` em **%s%%** (`%s`) às %s.\n\n```\n%s\n```\n\nAviso em 75%%, acionável em 85%% (volta a aviso abaixo de 80%%); a issue fecha sozinha abaixo de 70%%.\n\n%s' \
    "$1" "$MAQUINA" "$pct" "$MONTAGEM" "$(date '+%d/%m/%Y %H:%M')" "$resumo" "$LIMPEZA"
}

agora=$(date +%s)
ok=1
if ((nivel > nivel_ant)); then
  if ((nivel == ACAO)); then rot="Acionável"; rotulos="tipo::relato,produto::plataforma,prioridade::P2"
  else rot="Aviso"; rotulos="tipo::relato,produto::plataforma"; fi
  aberta; a=$?
  if ((a == 0)); then
    comenta "$(texto "$rot")" || ok=0
    ((nivel == ACAO)) && { rotula prioridade::P2 || ok=0; }
  elif ((a == 1)); then
    abre "$(texto "$rot")" "$rotulos" || ok=0
  else ok=0; fi
  ultimo=$agora
elif ((nivel < nivel_ant)); then
  aberta; a=$?
  if ((a == 0)); then
    if ((nivel == 0)); then { comenta "$(texto "Normalizado")" && fecha; } || ok=0
    else { comenta "$(texto "Desceu para aviso")" && desrotula prioridade::P2; } || ok=0; fi
  elif ((a == 2)); then ok=0; fi
  ((nivel == 0)) && iid=""
  ultimo=$agora
elif ((nivel == ACAO && agora - ultimo >= 86400)); then
  aberta; a=$?
  if ((a == 0)); then comenta "$(texto "Segue acionável")" || ok=0
  elif ((a == 1)); then abre "$(texto "Acionável")" "tipo::relato,produto::plataforma,prioridade::P2" || ok=0
  else ok=0; fi
  ultimo=$agora
fi

((ok)) || { echo "alarme-disco: falha na API do GitLab; tento de novo na próxima rodada" >&2; exit 1; }
printf '%s %s %s\n' "$nivel" "${iid:--}" "$ultimo" >"$ESTADO"
echo "alarme-disco: $MAQUINA $MONTAGEM ${pct}% nível=$nivel issue=${iid:--}"
