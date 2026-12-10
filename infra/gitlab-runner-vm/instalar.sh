#!/usr/bin/env bash
# Instala o GitLab Runner com executor custom: cada job em uma VM nova, sobre a imagem-base de infra/runner-vm, que
# precisa estar instalado antes (rede, firewall, chaves e imagem-base são os mesmos).
#
#   sudo GL_RUNNER_VERSAO=19.6.2 CI_VM_WAN_LIBERADO_IPS="IP_DO_GITLAB" infra/gitlab-runner-vm/instalar.sh
#
# GL_RUNNER_VERSAO     versão do pacote gitlab-runner; acompanhe a do servidor GitLab.
# CI_VM_WAN_LIBERADO_IPS  IPs da sub-rede pública do host que as VMs podem alcançar (TCP 443): o GitLab e o
#                      registry, quando estão na mesma sub-rede. Vai para /etc/evocode-ci/firewall.env.
# GL_VM_POSICOES       posições de 1 a 10 da rede ci-runners usadas aqui (padrão "7 8 9 10"). Nunca as de um
#                      ci-runner@N habilitado: o prepare recusa essas.
#
# O registro fica de fora: o token do runner é colado por quem administra, no prompt do `gitlab-runner register`.
set -euo pipefail

[[ "$(id -u)" -eq 0 ]] || { echo "erro: rode com sudo." >&2; exit 1; }
VERSAO="${GL_RUNNER_VERSAO:?informe GL_RUNNER_VERSAO, por exemplo 19.6.2}"
[[ "$VERSAO" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "erro: versão inválida: $VERSAO" >&2; exit 1; }
POSICOES="${GL_VM_POSICOES:-7 8 9 10}"
for n in $POSICOES; do
  [[ "$n" =~ ^([1-9]|10)$ ]] || { echo "erro: posição fora de 1 a 10: $n" >&2; exit 1; }
  if systemctl is-enabled --quiet "ci-runner@$n" 2>/dev/null; then
    echo "erro: a posição $n é do ci-runner@$n (Actions). Escolha outras em GL_VM_POSICOES." >&2
    exit 1
  fi
done

AQUI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ETC=/etc/evocode-ci
DRIVER=/opt/evocode-gitlab-vm

for f in /var/lib/libvirt/images/ci-runner-base.qcow2 "$ETC/vm_ed25519" "$ETC/vm_known_hosts" /usr/local/sbin/ci-runner-firewall; do
  [[ -e "$f" ]] || { echo "erro: falta $f. Rode infra/runner-vm/instalar.sh antes." >&2; exit 1; }
done

# 1. Firewall: exceções da sub-rede pública. Roda o script direto, sem reiniciar o serviço: o libvirtd depende dele,
#    e um restart reiniciaria o libvirtd e os ci-runner@N, derrubando os jobs do Actions em andamento.
if [[ -n "${CI_VM_WAN_LIBERADO_IPS:-}" ]]; then
  printf 'CI_VM_WAN_LIBERADO_IPS="%s"\nCI_VM_WAN_LIBERADO_PORTAS="%s"\n' \
    "$CI_VM_WAN_LIBERADO_IPS" "${CI_VM_WAN_LIBERADO_PORTAS:-443}" >"$ETC/firewall.env"
  chmod 600 "$ETC/firewall.env"
fi
install -m 755 "$AQUI/../runner-vm/firewall.sh" /usr/local/sbin/ci-runner-firewall
/usr/local/sbin/ci-runner-firewall
nft list chain inet ci_vm passagem

# 2. Pacote do GitLab Runner, versão fixa (o helper-images precisa vir na mesma versão).
# Impressão digital da chave de assinatura de packages.gitlab.com (RSA 4096, válida até 2028-02-06).
CHAVE_FPR="${GL_RUNNER_CHAVE_FPR:-F6403F6544A38863DAA0B6E03F01618A51312F3F}"
CHAVEIRO=/usr/share/keyrings/gitlab-runner-archive-keyring.gpg
if [[ ! -f "$CHAVEIRO" ]]; then
  CHAVE="$(mktemp)"
  curl -fsSL https://packages.gitlab.com/runner/gitlab-runner/gpgkey | gpg --dearmor >"$CHAVE"
  if ! gpg --show-keys --with-colons "$CHAVE" | grep -q "^fpr:::::::::$CHAVE_FPR:"; then
    rm -f "$CHAVE"
    echo "erro: a chave baixada não tem a impressão digital esperada ($CHAVE_FPR); nada foi instalado." >&2
    exit 1
  fi
  install -m 644 "$CHAVE" "$CHAVEIRO"
  rm -f "$CHAVE"
fi
# shellcheck disable=SC1091
CODINOME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
echo "deb [signed-by=$CHAVEIRO] https://packages.gitlab.com/runner/gitlab-runner/debian/ $CODINOME main" \
  >/etc/apt/sources.list.d/gitlab-runner.list
apt-get update -qq
apt-mark unhold gitlab-runner gitlab-runner-helper-images >/dev/null 2>&1 || true
# Sem isto, o postinst do pacote roda `clear-docker-cache prune` e apaga redes, contêineres e imagens sem uso do
# Docker do host, que não são do runner (aconteceu na primeira instalação: redes de projetos compose parados).
export NO_DOCKER_PRUNE=1
apt-get install -y -qq --allow-downgrades "gitlab-runner=$VERSAO-1" "gitlab-runner-helper-images=$VERSAO-1"
# Sem atualização sozinha: o runner acompanha a versão do servidor, por decisão de quem administra.
apt-mark hold gitlab-runner gitlab-runner-helper-images >/dev/null

# 3. Driver do executor custom.
install -d -m 755 "$DRIVER"
for f in base.sh prepare.sh run.sh cleanup.sh limpa-orfas.sh; do
  install -m 755 "$AQUI/$f" "$DRIVER/$f"
done
install -m 644 "$AQUI/config-template.toml" "$DRIVER/config-template.toml"
printf 'GL_VM_POSICOES="%s"\nGL_VM_VCPUS="%s"\nGL_VM_RAM_MB="%s"\n' \
  "$POSICOES" "${GL_VM_VCPUS:-12}" "${GL_VM_RAM_MB:-10240}" >"$ETC/gitlab-vm.env"
chmod 600 "$ETC/gitlab-vm.env"

# 4. Serviço: sobe depois do firewall e do libvirtd, para com eles e limpa VM órfã ao iniciar.
install -d -m 755 /etc/systemd/system/gitlab-runner.service.d
install -m 644 "$AQUI/gitlab-runner-vm.conf" /etc/systemd/system/gitlab-runner.service.d/evocode-vm.conf
CONF=/etc/gitlab-runner/config.toml
install -d -m 700 /etc/gitlab-runner
if [[ ! -s "$CONF" ]]; then
  printf 'concurrent = 1\ncheck_interval = 0\nshutdown_timeout = 0\n' >"$CONF"
fi
chmod 600 "$CONF"
systemctl daemon-reload
systemctl enable --now gitlab-runner >/dev/null
systemctl restart gitlab-runner
systemctl --no-pager --lines=0 status gitlab-runner || true

cat <<EOF

Pronto. Falta o registro, com o token glrt- do runner criado no GitLab (cole no prompt, não na linha de comando):

  sudo gitlab-runner register --url https://gitlab.evocode.cloud --executor custom \\
    --template-config $DRIVER/config-template.toml

EOF
