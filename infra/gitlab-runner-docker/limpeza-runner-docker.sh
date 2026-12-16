#!/bin/bash
# Limpeza do Docker do GitLab Runner (executor docker) em srv-evo-gitlab-runner-01.
# Retenção: skills/higiene-e-retencao/references/retencao-e-limpeza.md (nexthop-dev-standards), decidida em 16/12/2026.
#
#   diario  (04:30) containers parados do runner há 24 h; imagens criadas há mais de 72 h e sem container;
#                   build cache de 72 h; volumes de cache do runner sem uso há 7 dias; lista no log os volumes
#                   fora do padrão (esses só saem com confirmação humana); depois roda a pressão.
#   pressao (de hora em hora) acima de 70% de uso, apaga volumes de cache do runner, o parado há mais tempo
#                   primeiro, até voltar a 60%, poupando os usados nas últimas 3 h.
#
# Volume de cache do runner = nome runner-*-cache-* E rótulo com.gitlab.gitlab-runner.managed=true; qualquer outro
# volume sem container só vai para o log. Nenhum volume montado por container (rodando ou parado) sai. "Último uso" =
# o mais novo entre a criação do volume, o mtime de qualquer entrada e o atime de arquivo. Limite: com relatime, a
# leitura só move o atime se ele for anterior ao mtime ou tiver mais de 24 h (com noatime, nunca). O cache só
# restaurado conta para os 7 dias, mas não para as 3 h da pressão, que pode apagar um cache lido há pouco; o job
# seguinte refaz o cache.
# Uso do disco = partição do data-root do Docker, que é o que esta limpeza libera.
set -uo pipefail
MODO="${1:-diario}"
DIAS_VOLUME="${DIAS_VOLUME:-7}"
HORAS_IMAGEM="${HORAS_IMAGEM:-72}"
HORAS_CONTAINER="${HORAS_CONTAINER:-24}"
PRESSAO_LIMITE="${PRESSAO_LIMITE:-70}"
PRESSAO_ALVO="${PRESSAO_ALVO:-60}"
POUPA_HORAS="${POUPA_HORAS:-3}"
LOG="${LOG:-/var/log/limpeza-runner-docker.log}"
ROTULO=com.gitlab.gitlab-runner.managed=true
DADOS="${DADOS:-$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)}"

exec 9>/run/limpeza-runner-docker.lock
flock -n 9 || exit 0

reg() { printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$MODO" "$*" >>"$LOG"; }
uso() { df --output=pcent "$DADOS" | tail -1 | tr -dc 0-9; }
disco() { df -h --output=size,used,avail,pcent "$DADOS" | tail -1 | tr -s ' '; }
cache_volumes() { docker volume ls -q --filter "label=$ROTULO" | grep -E '^runner-.*-cache-'; }
em_uso() { [[ -n $(docker ps -aq --filter "volume=$1") ]]; }
# A criação conta como uso: volume que um job acabou de criar ainda não tem container e o cache restaurado nele
# traz datas antigas (medido em 16/12/2026: um volume criado no início do job entrou como candidato).
ultimo_uso() {
  local d c
  d=$(docker volume inspect -f '{{.Mountpoint}}' "$1" 2>/dev/null) || { date +%s; return; }
  c=$(date -d "$(docker volume inspect -f '{{.CreatedAt}}' "$1")" +%s 2>/dev/null || date +%s)
  { echo "$c"; find "$d" \( -type f -printf '%T@\n%A@\n' \) -o -printf '%T@\n' 2>/dev/null; } | sort -n | tail -1 | cut -d. -f1
}
tamanho() { du -sh "$(docker volume inspect -f '{{.Mountpoint}}' "$1")" 2>/dev/null | cut -f1; }
apaga_volume() {
  local v=$1 motivo=$2 t
  t=$(tamanho "$v")
  if docker volume rm "$v" >/dev/null 2>&1; then reg "volume apagado $v ($t, $motivo)"
  else reg "volume poupado $v (em uso agora)"; return 1; fi
}
# lista "ultimo_uso nome" dos volumes de cache que nenhum container monta, do mais antigo ao mais novo
candidatos() {
  local v
  for v in $(cache_volumes); do
    em_uso "$v" && continue
    printf '%s %s\n' "$(ultimo_uso "$v")" "$v"
  done | sort -n
}

pressao() {
  local antes agora limite u v
  antes=$(uso)
  ((antes >= PRESSAO_LIMITE)) || return 0
  reg "pressão: disco em ${antes}% (limite ${PRESSAO_LIMITE}%), apagando cache até ${PRESSAO_ALVO}%"
  agora=$(date +%s)
  limite=$((agora - POUPA_HORAS * 3600))
  while read -r u v; do
    (($(uso) <= PRESSAO_ALVO)) && break
    ((u < limite)) || break
    apaga_volume "$v" "pressão; último uso $(date -d "@$u" '+%Y-%m-%d %H:%M')"
  done < <(candidatos)
  reg "pressão: fim em $(uso)% ($(disco))"
  (($(uso) > PRESSAO_ALVO)) && reg "pressão: não chegou a ${PRESSAO_ALVO}%; o resto é cache usado nas últimas ${POUPA_HORAS} h ou fora do padrão"
}

diario() {
  local limite u v n=0
  reg "início: $(disco)"
  docker system df >>"$LOG" 2>&1
  docker container prune -f --filter "label=$ROTULO" --filter "until=${HORAS_CONTAINER}h" 2>&1 | tail -1 | sed 's/^/  containers: /' >>"$LOG"
  docker image prune -af --filter "until=${HORAS_IMAGEM}h" 2>&1 | tail -1 | sed 's/^/  imagens: /' >>"$LOG"
  docker builder prune -af --filter "until=${HORAS_IMAGEM}h" 2>&1 | tail -1 | sed 's/^/  build cache: /' >>"$LOG"
  limite=$(($(date +%s) - DIAS_VOLUME * 86400))
  while read -r u v; do
    ((u < limite)) || break
    apaga_volume "$v" "sem uso desde $(date -d "@$u" '+%Y-%m-%d')" && n=$((n + 1))
  done < <(candidatos)
  reg "volumes de cache sem uso há ${DIAS_VOLUME} dias: $n apagados"
  # Fora do padrão (nome ou rótulo): só listar. Sai com confirmação humana.
  for v in $(docker volume ls -q | grep -vxF -f <(cache_volumes)); do
    em_uso "$v" && continue
    reg "fora do padrão, sem container: $v ($(tamanho "$v"), criado $(docker volume inspect -f '{{.CreatedAt}}' "$v" | cut -c1-16)) — decisão humana"
  done
  pressao
  reg "fim: $(disco)"
  docker system df >>"$LOG" 2>&1
  tail -n 5000 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
}

case "$MODO" in
  diario) diario ;;
  pressao) pressao ;;
  *) echo "uso: $0 diario|pressao" >&2; exit 2 ;;
esac
