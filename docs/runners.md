# Runners próprios

> **GitHub Actions aposentado em 10/12/2026.** O CI roda no GitLab da casa (seções "GitLab CI" abaixo). O Actions do
> `routerdeck-src` foi desligado, os runners self-hosted (`mac-mini`, `win-ltsc` e o ciclo `ci-runner@1..3`) foram
> removidos do GitHub e das máquinas, e `ci-runner@.service`, `ci-runner-ciclo` e `runners.env` saíram do host. Ficam
> a imagem-base, a rede `ci-runners`, o `ci-runner-firewall` e a chave das VMs, que o runner `linux-vm` do GitLab usa.
> As seções sobre o Actions ficam como histórico do desenho.

Os builds rodam em máquinas nossas, pelo próprio GitHub Actions: os workflows, a aba Actions e os checks do PR
continuam iguais. Só muda o `runs-on`. **Cada job roda em uma VM nova, descartada ao final.** O motivo está na
[ADR 0001](adr/0001-runners-proprios.md).

Este repositório é público: aqui entram a estrutura e os scripts, sem segredo nem endereço real de máquina.

## Como usar

### Em um workflow

```yaml
jobs:
  testes:
    runs-on: [self-hosted, evocode-linux]
```

### Em um workflow reutilizável desta casa

A entrada é JSON, então as aspas fazem parte do valor:

```yaml
jobs:
  ci:
    uses: evocode-ia/evocode-ci/.github/workflows/laravel-ci.yml@v1
    with:
      runs-on: '["self-hosted","evocode-linux"]'
      php-version: "8.5"
```

Sem essa entrada, o job pede `ubuntu-latest`. Se os runners hospedados estiverem desligados na organização, ele fica
em `queued`, sem falhar.

### O que muda em relação ao `ubuntu-latest`

- **Sistema:** Ubuntu 24.04 com Docker, buildx, Compose, `git`, `jq`, `build-essential` e PHP 8.5 já instalado, com
  `redis` e `pcov`. Outra versão do PHP o `setup-php` instala no job; o 8.6 ainda não serve, porque o phpredis e o pcov
  não compilam nele. O resto vem pelas actions de sempre (`setup-node`, `setup-python`), que funcionam igual.
- **Ubuntu 24.04, não 26.04.** O `ubuntu-latest` do GitHub já é 26.04, mas o PPA `ondrej/php`, de onde vem o PHP
  pré-instalado, ainda não publica para o 26.04 (conferido em 07/12/2026). Sobe quando ele publicar.
- **Imagens de serviço:** `mysql:26.10`, `pgvector/pgvector:1.0.0-pg19-trixie` (fixada por digest) e `alpine:3.25` já
  estão na VM. O job só aproveita a imagem se pedir exatamente essa tag; `pgvector/pgvector:pg19` baixa de novo. Outras
  são baixadas a cada job, porque nada persiste. Se aparecer limite de downloads do Docker Hub, adicione a imagem em
  `infra/runner-vm/user-data.yaml` e refaça a imagem-base. Percona saiu da casa: o banco MySQL é o `mysql` oficial.
- **O cache do GitHub é lento aqui.** O download medido foi de 0,8 MB/s, e às vezes trava; a espera tem limite de 3
  minutos, e depois o job segue sem cache.
- **Falta algo?** Instale no próprio job ou peça para adicionar à imagem-base.

### Onde acompanhar

| O quê | Onde |
|---|---|
| Builds e logs | Aba **Actions** do repositório e checks do PR |
| Estado dos runners | Settings → Actions → Runners, da organização. O nome muda a cada job: `ci-runner-01-<horário>` |

## Devs externos

Ninguém precisa de acesso às máquinas, à VPN nem aos segredos: basta a conta no GitHub, com acesso ao repositório.
O dev abre o PR e vê o resultado nos checks, como em qualquer projeto.

**Ao dar acesso, leve em conta:** quem tem permissão de escrita em um repositório executa código como root na VM do
job e consegue ler os segredos do Actions **daquele repositório**, porque basta alterar um workflow em uma branch.
Isso vale para qualquer CI assim. A VM descartável e a amarração de IP por porta existem para esse código não sobreviver
ao job nem alcançar jobs de outros repositórios.

A permissão base da organização também conta: se ela for "escrita", todo membro tem esse poder em todo repositório, e uma
senha roubada basta sem 2FA obrigatório.

Não abra PR de fork nos runners sem revisar o workflow antes: quem só tem leitura também conseguiria executar código.

**Ao retirar o acesso de alguém que tinha escrita:** avalie a rotação dos segredos dos repositórios a que a pessoa tinha
acesso.

## Como está montado

```mermaid
flowchart LR
  gh["GitHub Actions"]
  subgraph host["Host"]
    ciclo["Serviço ci-runner@N<br/>guarda a credencial de registro"]
    base[("Imagem-base<br/>somente leitura")]
    fw["Firewall ci-runner-firewall"]
    subgraph rede["Rede própria das VMs"]
      vm["VM ci-runner-0N<br/>um job e descarta"]
    end
  end
  base -- "disco novo a cada job" --> vm
  ciclo -- "configuração de uso único" --> vm
  vm -- "conexão de saída" --> fw --> gh
  ciclo -- "pede a configuração" --> gh
```

| Peça | Onde | O que faz |
|---|---|---|
| `infra/runner-vm/instalar.sh` | Roda no host | Instala QEMU e libvirt, cria a rede isolada, monta a imagem-base e liga os serviços |
| `infra/runner-vm/ciclo-runner.sh` | Serviço `ci-runner@N` | Cria a VM, registra para um job, espera, descarta e recomeça |
| `infra/runner-vm/firewall.sh` | Serviço `ci-runner-firewall` | Regras que isolam a rede das VMs |
| `infra/runner-vm/user-data.yaml` | Montagem da imagem-base | Pacotes, PHP, imagens de serviço e o runner |

### O ciclo de um runner

1. O disco da VM é recriado, por cima da imagem-base, que nunca é alterada.
2. A VM sobe e o serviço pede ao GitHub uma configuração de uso único (`generate-jitconfig`).
3. O runner recebe um job, roda e termina.
4. A VM é destruída e o ciclo recomeça. A VM leva cerca de 30 segundos para ficar pronta.

O host não confia na VM para saber que acabou: confere no GitHub se o runner ainda existe e destrói a VM quando ele some,
ou ao passar de 8 horas de vida. Sumir é o GitHub responder 404 três vezes sem um 200 no meio, com cerca de 30 segundos
entre uma consulta e outra. Erro 5xx, limite de uso ou falta de rede vão para o log do serviço e não contam.

A credencial que pede a configuração fica no host, fora do alcance do job. Os runners não recebem conexão de fora:
buscam trabalho no GitHub. Nenhuma porta é aberta no host.

O firewall sobe antes do `libvirtd` e fecha tudo até descobrir a rota padrão. São duas tabelas `nft` próprias:

- **`ci_vm`:** bloqueios de IP, com prioridade anterior à do iptables. Continuam valendo quando o Docker ou o Tailscale
  reordenam as próprias regras ao reiniciar.
- **`ci_vm_l2`:** amarra cada porta da rede (`civmNN`) ao MAC e ao IP da própria VM. Sem ela, um job com root assume o IP
  de outra VM e recebe do host a configuração de registro que era dela.

Se o serviço `nftables` do host for habilitado com o `flush ruleset` padrão, as duas tabelas são apagadas, e parte do
isolamento cai. O ciclo confere isso: sem as tabelas, destrói a VM em execução e não sobe outra.

## Segurança

**Premissa:** quem tem escrita em um repositório executa código como root na VM do job. A VM é tratada como máquina
comprometida, e o estrago precisa ficar nela e acabar com ela.

| Proteção | Como |
|---|---|
| Nada passa de um job para o outro | Disco novo a cada job, a partir de imagem somente leitura |
| Sem credencial de registro na VM | Só uma configuração de uso único, entregue pela entrada padrão |
| Sem acesso ao host | VM separada, sem arquivo do host; tabela `nft` `ci_vm` |
| Sem acesso à rede local e à tailnet | A mesma tabela bloqueia redes privadas, `100.64.0.0/10`, metadata, IPv6 e a sub-rede pública do host. Exceção opcional: IPs em `/etc/evocode-ci/firewall.env` (`CI_VM_WAN_LIBERADO_IPS`), só TCP e só nas portas de `CI_VM_WAN_LIBERADO_PORTAS` (padrão 443), para o GitLab quando ele está na mesma sub-rede |
| Sem acesso entre as VMs | Portas isoladas na bridge (`port isolated`) e IP e MAC amarrados por porta (`ci_vm_l2`) |
| Sem assumir outra VM | `ci_vm_l2` descarta MAC, ARP e IP de origem que não sejam os da própria porta |
| Teto de conexões por VM | Protege a tabela de conexões, que é compartilhada com o host |
| Sem virtualização aninhada | `disable=svm`: menos superfície do KVM do host |
| Sem repositório público nos runners | Grupo com `allows_public_repositories: false`; o ciclo recusa registrar se isso mudar |
| Chaves só para isto | A de administração não é pessoal, e a de host é conferida a cada conexão |

**O que continua aberto:**

- **Segredos do repositório do próprio job.** Quem tem escrita consegue lê-los, como em qualquer CI.
- **A chave de host é a mesma em todas as VMs.** Um job com root pode copiá-la. A garantia de que o host fala com a VM
  certa vem da amarração de IP por porta, não dessa chave.
- **Credencial no host.** Sem `/etc/evocode-ci/gh-token`, o serviço usa o `gh` de `CI_GH_USER`, que precisa de `admin:org`:
  qualquer processo desse usuário vira administrador da organização. Prefira um PAT fine-grained só com permissão de
  **Self-hosted runners**, em arquivo modo 600 de root, e retire `admin:org` do login pessoal.
- **Saída pela internet com o IP do servidor.** Ao contrário do `ubuntu-latest`, o job sai com o IP deste host. Se algum
  serviço libera esse IP em allowlist (SSH, banco, painel), o job herda a confiança: revise essas listas. E-mail (25, 465 e
  587) fica bloqueado.
- **Sem teto de banda e de I/O.** Um job pode ocupar a rede e o disco do host enquanto roda.
- **Disco.** Cada VM usa até 120 GB. O `instalar.sh` confere o espaço livre, mas ele continua dividido com o host.

**Em caso de incidente:** pare o serviço `ci-runner@N`, confira em Settings → Actions → Runners se sobrou algum runner,
remova-o e faça a rotação dos segredos do repositório envolvido.

**Depois de mudar o firewall, repita o teste de isolamento** (abaixo).

## Operação

Comandos rodados no host, por quem administra.

### Instalar

Use o hash de `noble-server-cloudimg-amd64.img` publicado em
`https://cloud-images.ubuntu.com/noble/current/SHA256SUMS`. `CI_GH_USER` é o usuário do host cujo `gh` tem `admin:org`:

```bash
sudo CI_ORG=evocode-ia CI_GH_USER=USUARIO CI_RUNNERS=3 CI_VM_IMG_SHA256=HASH infra/runner-vm/instalar.sh
```

Para dar `admin:org` ao `gh` em servidor sem navegador, rode o comando abaixo como `CI_GH_USER`, aperte Enter e
autorize o código em `https://github.com/login/device`:

```bash
GH_BROWSER=true gh auth refresh -h github.com -s admin:org
```

**Dimensione pela memória:** cada runner usa até 6 vCPU e 10 GB de RAM. Um runner atende um job por vez.

### Mudar a capacidade

```bash
sudo systemctl enable --now ci-runner@4
```

```bash
sudo systemctl disable --now ci-runner@4
```

Vão de 1 a 10; confira a memória antes de subir mais um, porque só o `instalar.sh` faz essa checagem. **Parar o serviço
derruba o job em andamento.** Cada organização precisa dos próprios runners; para outra, é preciso outra instalação.

**Não confirmado:** o GitHub só documenta runner próprio em workflow reutilizável quando ele é da mesma organização de
quem chama. Em outra organização, teste com um consumidor real antes de passar `runs-on` a este repositório.

### Atualizar a imagem-base

Refaz a imagem com pacotes novos. Rode de novo o `instalar.sh`: ele reinicia os serviços, então espere a fila esvaziar.

### Migrar de servidor

Os runners não guardam nada que precise ser levado, então não há backup a restaurar:

1. No servidor novo, rode o `instalar.sh`. A partir daí, os dois servidores atendem jobs.
2. No antigo, pare os serviços e apague as VMs:

   ```bash
   sudo systemctl disable --now ci-runner@1 ci-runner@2 ci-runner@3
   ```

   ```bash
   sudo virsh undefine ci-runner-01 --remove-all-storage
   ```

3. Para remover o isolamento do servidor antigo, se ele continuar em uso:

   ```bash
   sudo systemctl disable --now ci-runner-firewall
   ```

### Testar o isolamento

De dentro de uma VM, cada comando abaixo precisa falhar. Use um endereço real de cada tipo: o host pela bridge e pelo
IP público, uma porta publicada pelo Docker do host, uma máquina da tailnet, um vizinho da sub-rede pública e outra VM.
Com exceção em `firewall.env`, teste também o IP liberado em outra porta (precisa falhar) e na 443 (precisa conectar).

```bash
timeout 4 bash -c 'exec 3<>/dev/tcp/ENDERECO/PORTA' && echo VAZOU || echo bloqueado
```

Para entrar em uma VM:

```bash
sudo ssh -i /etc/evocode-ci/vm_ed25519 -o UserKnownHostsFile=/etc/evocode-ci/vm_known_hosts ci@10.77.0.10
```

Repita depois de reiniciar o host, o Docker ou o Tailscale.

### Rotina

| Tarefa | Como |
|---|---|
| Ver as VMs | `sudo virsh list --all` |
| Ver um runner | `systemctl status ci-runner@1` e `journalctl -u ci-runner@1` |
| Testar o isolamento | `sudo infra/gitlab-runner-vm/testar-isolamento.sh BLOQUEADOS LIBERADOS` (listas `IP:PORTA`): sobe uma VM pelo driver e tenta cada destino de dentro dela |
| Atualizar o runner | Automático, mas volta à versão da imagem-base a cada job: refaça a imagem de tempos em tempos |
| Limpar disco | Automático: o disco da VM é refeito a cada job |

### Problemas comuns

| Sintoma | Verifique |
|---|---|
| Job parado em "Waiting for a runner" | Runner ocupado ou serviço parado. Veja `systemctl status 'ci-runner@*'`; aumente a capacidade se for fila |
| `ci-runner@N` em erro de configuração | O `gh` de `CI_GH_USER` sem `admin:org`: o log mostra que o GitHub não entregou a configuração |
| Job com `ubuntu-latest` sempre em `queued` | Runners hospedados desligados na organização: troque o `runs-on` |
| Job em `queued` em repositório público | Os runners próprios não atendem repositório público |
| Job falha sozinho depois de 10 minutos | A VM caiu com ele em andamento. O job não é repetido: dispare de novo. O serviço recria a VM sozinho |
| Teste de frontend falha por tempo, às vezes | O host está sob carga, porque os runners dividem a CPU com o desenvolvimento e outras VMs. Medido com load acima de 15: 3 de 1553 testes estouraram 5 s. Repita o job; se for frequente, reduza runners ou aumente o limite de tempo no projeto |
| `startup_failure`, sem job criado | Cobrança da organização. O erro só aparece na página do run, na web: confira **Payment information** |
| VM sem internet | `sudo systemctl restart ci-runner-firewall`; depois, `sudo virsh net-list` |

## GitLab CI: executor custom

O mesmo host atende o GitLab, com o GitLab Runner e um executor custom (modelo: `docs/executors/custom_examples/libvirt.md`
do GitLab Runner). A VM é a mesma do Actions: imagem-base, rede, firewall, chaves e amarração de IP por porta. Muda
quem cria e destrói a VM: o próprio runner, a cada job, em vez do serviço `ci-runner@N`.

| Peça | Onde | O que faz |
|---|---|---|
| `infra/gitlab-runner-vm/instalar.sh` | Roda no host | Instala o pacote `gitlab-runner` em versão fixa, o driver em `/opt/evocode-gitlab-vm` e as exceções do firewall |
| `prepare.sh` | `prepare_exec` | Reserva uma posição livre, cria a VM `gl-runner-NN` sobre a imagem-base e copia para ela o `gitlab-runner` do host (artefatos e cache) |
| `run.sh` | `run_exec` | Manda o script de cada etapa pela entrada padrão do SSH e roda como `runner` (sudo sem senha e grupo `docker`) |
| `cleanup.sh` | `cleanup_exec` | Destrói a VM, apaga o disco e libera a posição |
| `limpa-orfas.sh` | `ExecStartPre` do serviço | Destrói VM que sobrou de um job interrompido por parada do serviço |

**Posições:** cada VM usa uma posição de 1 a 10 da rede `ci-runners` (porta `civmNN`, MAC e IP `.9+N`). As do GitLab
ficam em `GL_VM_POSICOES` (`/etc/evocode-ci/gitlab-vm.env`, padrão `7 8 9 10`), e o `prepare.sh` recusa uma posição
cujo `ci-runner@N` esteja habilitado: Actions e GitLab nunca pegam a mesma VM.

**O job roda direto na VM**, em shell, como no Actions: `image:` e `services:` do `.gitlab-ci.yml` não valem neste
executor. Para um contêiner, use o Docker da VM no próprio script.

**Sem cache entre jobs:** o cache do GitLab fica dentro da VM e vai embora com ela. Cache persistente pede cache
distribuído (S3) no `config.toml`.

**O token `glrt-` fica só no host**, em `/etc/gitlab-runner/config.toml` (root, modo 600). O serviço roda como root,
porque cria as VMs; o job nunca roda no host.

### Instalar

O `infra/runner-vm/instalar.sh` precisa ter rodado antes. Use a versão do servidor GitLab e o IP dele, se estiver na
sub-rede pública do host:

```bash
sudo GL_RUNNER_VERSAO=19.6.2 CI_VM_WAN_LIBERADO_IPS="IP_DO_GITLAB" infra/gitlab-runner-vm/instalar.sh
```

Crie o runner no GitLab com as tags. Como a VM é descartável, ele pode atender a instância inteira (**Admin → CI/CD →
Runners → New instance runner**); um runner de grupo não vira de instância depois. Nome no padrão `<máquina> (<função>)`, com a máquina em `<tipo>-<empresa>-<serviço>-<NN>`,
por exemplo `srv-evo-build-01 (linux-vm)`. Registre colando o token no prompt, nunca na linha de comando, e troque o token
logo depois se ele aparecer em algum lugar (`gitlab-runner reset-token --name NOME`):

```bash
sudo gitlab-runner register --url https://GITLAB --executor custom --template-config /opt/evocode-gitlab-vm/config-template.toml --name "srv-evo-build-01 (linux-vm)"
```

`limit` no `config.toml` é quantas VMs sobem ao mesmo tempo, e `concurrent` precisa ser pelo menos isso. Dimensione
pela memória: cada VM usa até `GL_VM_RAM_MB` (padrão 10 GB), e o processo do QEMU passa disso com o cache de disco. O
`srv-evo-build-01` (62 GB) roda `limit = 2` (posições 7 e 8) com `request_concurrency = 2`, porque divide a memória com
a VM Windows (16 GB), os contêineres de desenvolvimento e o `/tmp`, que é tmpfs de 32 GB em RAM. Em 10/12/2026, com
`limit = 4`, o host entrou em OOM: o kernel matou a VM Windows e o runner perdeu o buffer de log dos jobs em `/tmp`, que
o GitLab encerrou depois por `no_updates_running`. As VMs do Actions eram menores (até 2 GB), então a conta antiga não vale.

### Operar

| Tarefa | Como |
|---|---|
| Ver as VMs | `sudo virsh list --all \| grep gl-runner` |
| Log do runner | `journalctl -u gitlab-runner` |
| Posições em uso | `sudo ls /run/evocode-gitlab-vm` |
| Testar o isolamento | `sudo infra/gitlab-runner-vm/testar-isolamento.sh BLOQUEADOS LIBERADOS` (listas `IP:PORTA`): sobe uma VM pelo driver e tenta cada destino de dentro dela |
| Atualizar o runner | `sudo GL_RUNNER_VERSAO=X.Y.Z infra/gitlab-runner-vm/instalar.sh`: o pacote fica em `hold` |

## GitLab CI: runners shell de Windows e macOS

Instaladores e testes nativos rodam em máquinas fixas, com executor shell e um job por vez (`concurrent = 1`,
`run_untagged = false`): `win-evo-build-01 (windows)` (tag `evocode-windows`, `pwsh` como o usuário `Docker` da VM
Windows 11 LTSC) e `mac-evo-build-01 (macos)` (tag `evocode-macos`, `bash` no usuário do Mac mini). Os dois são de
instância e não protegidos. Assinatura e notarização rodam só nos runners protegidos da mesma máquina,
`win-evo-build-01 (windows-sign)` e `mac-evo-build-01 (macos-sign)` (tags `evocode-windows-sign` e
`evocode-macos-sign`, `access_level = ref_protected`), com variável protegida e mascarada. Eles dividem o usuário e o
`concurrent = 1` com o runner de build: impedem que ref não protegida rode a assinatura, mas não que um job anterior
deixe uma ferramenta adulterada no mesmo usuário; esse risco foi aceito.

No Mac o GitLab fica na mesma sub-rede, e a privacidade de Rede Local do macOS barra LaunchAgent e, no macOS 27,
também daemon com `UserName` de usuário comum ("no route to host"). Por isso o runner é o LaunchDaemon
`infra/gitlab-runner-shell/cloud.evocode.gitlab-runner.plist`: o processo roda como root (fora da restrição, Apple
TN3179) e os jobs como o usuário de build (`run --user`). Se o `git` do job ainda falhar ao conectar, libere o
`gitlab-runner` em Ajustes do Sistema → Privacidade e Segurança → Rede Local, na sessão gráfica desse usuário.

```bash
sed -e "s#HOME_DO_USUARIO#$HOME#g" -e "s#USUARIO#$(id -un)#g" cloud.evocode.gitlab-runner.plist >/tmp/gl.plist
sudo install -m 644 -o root -g wheel /tmp/gl.plist /Library/LaunchDaemons/cloud.evocode.gitlab-runner.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/cloud.evocode.gitlab-runner.plist
``` Não há VM descartável aqui: o checkout fica no disco entre jobs (`C:\gl\b`, `~/gl/b`), e o
`GIT_CLEAN_FLAGS` padrão (`-ffdx`) limpa o que o job anterior deixou no mesmo projeto.

O que sobra entre projetos sai pela limpeza diária às 04:30, em `infra/gitlab-runner-shell/`:

| Máquina | Script | Agendamento | Log |
|---|---|---|---|
| Windows | `C:\GitLab-Runner\limpeza.ps1` | tarefa agendada `GitLab Runner - limpeza`, como SYSTEM | `C:\GitLab-Runner\limpeza.log` |
| macOS | `~/gitlab-runner/limpeza.sh` | LaunchAgent `cloud.evocode.gitlab-runner-limpeza` | `~/gitlab-runner/limpeza.log` |

A limpeza apaga o checkout sem job há 7 dias e, no cache (`C:\gl\c`, `~/gl/c`), cada pasta de topo inteira quando nem ela nem nada dentro dela mudou em 7 dias (eram 14 até 16/12/2026): target do cargo e ferramenta baixada saem juntos, nunca pela metade. Job que reusa uma pasta de cache sem escrever nela (ferramenta extraída) dá `touch` nela para marcar o uso. Se o disco continuar abaixo
do mínimo (20 GB no Windows, 15 GB no Mac), apaga os checkouts mais antigos, poupando o que teve job nas últimas 3
horas. Não toca em nada fora das pastas do runner. O relógio da VM Windows precisa estar no fuso de Brasília, ou as
04:30 caem no horário de trabalho.

A VM Windows tem rede isolada: o contêiner `win-evo-build-01` fica na rede Docker `win-ci` (bridge `br-win-ci`,
172.31.77.0/29), e `infra/gitlab-runner-shell/win-firewall.nft`, carregado no host por
`evocode-ci-win-firewall.service`, deixa a VM sair só para a internet pública e para o GitLab em TCP 443. Host, LAN,
outras redes do Docker e do libvirt, tailnet, a faixa pública da casa e os Proxmox ficam bloqueados; vale para a VM
inteira, inclusive o runner do Actions. O macOS não tem isolamento de rede: o runner roda como o usuário do Mac, e o
`pf` só filtra por usuário.

## GitLab CI: capacidade dos runners docker

O `srv-evo-gitlab-runner-01` (16 núcleos, 62 GB) roda `concurrent = 7`: `docker` com `limit = 5` (3 CPU e 10 GB por
job, núcleos 0-11), `docker-build` com `limit = 1` (3 CPU, 8 GB) e `e2e` com `limit = 1` (4 CPU, 12 GB, núcleos
12-15). `request_concurrency` é 3 no `docker` e 2 nos outros dois: com 1, o long polling do GitLab segura a próxima
busca de job e a fila cresce mesmo com vaga livre (o runner avisa "Long polling issues detected" ao recarregar). Em
10/12/2026 a fila média do `docker` era de 15 min (p90 de 30 min) com `limit = 3` e `request_concurrency = 1`.

## GitLab CI: isolamento dos runners docker

Os jobs dos runners docker do `srv-evo-gitlab-runner-01` (`docker`, `docker-build`, `e2e`) passam por
`infra/gitlab-runner-docker/firewall.nft`, carregado por `evocode-ci-docker-firewall.service` numa tabela própria
(`inet evocode_ci`), que o Docker não toca. O contêiner do job sai para a internet pública e para o GitLab/registry
em TCP 443; host, LAN, tailnet, a faixa pública da casa e os Proxmox ficam bloqueados. Contêineres na mesma bridge
(o job e seus `services:`) seguem se falando. Um job que precise de algo interno falha de propósito: o caminho é
expor o serviço na internet com autenticação ou rodar o job em outro lugar.

```bash
sudo install -m 644 infra/gitlab-runner-docker/firewall.nft /etc/evocode-ci/docker-firewall.nft
sudo install -m 644 infra/gitlab-runner-docker/evocode-ci-docker-firewall.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now evocode-ci-docker-firewall
```

## Disco: limpeza e alarme

Em 16/12/2026 o `srv-evo-gitlab-runner-01` encheu 100% do disco com volumes de cache do executor docker. Desde então
as quatro máquinas de dev e CI têm uma limpeza automática e um alarme de disco. Só elas: outra máquina entra por
decisão do dono. A retenção foi decidida no mesmo dia e está na skill `higiene-e-retencao` da camada
`nexthop-dev-standards` (`references/retencao-e-limpeza.md`).

| Máquina | Limpeza | Alarme |
|---|---|---|
| `srv-evo-gitlab-runner-01` (runner docker) | `infra/gitlab-runner-docker/limpeza-runner-docker.sh`, timers de sistema | `infra/alarme-disco/alarme-disco.sh`, timer de sistema |
| `srv-evo-build-01` (dev, `linux-vm`, VM Windows) | `infra/maquina-dev/limpeza-docker-dev.sh`, timer de usuário | `infra/alarme-disco/alarme-disco.sh`, timer de usuário |
| `mac-evo-build-01` (runner shell) | `infra/gitlab-runner-shell/limpeza.sh` (seção acima) | `infra/alarme-disco/alarme-disco.sh`, LaunchAgent |
| `win-evo-build-01` (runner shell) | `infra/gitlab-runner-shell/limpeza.ps1` (seção acima) | `infra/alarme-disco/alarme-disco.ps1`, tarefa agendada |

### Limpeza do runner docker

`limpeza-runner-docker.sh`, instalado como `/usr/local/sbin/limpeza-runner-docker`, roda como root em dois modos. O log
dos dois é `/var/log/limpeza-runner-docker.log` (fica nas 5000 linhas mais novas), com `docker system df` no início e
no fim do modo diário.

| Modo | Quando | O que apaga |
|---|---|---|
| `diario` | `limpeza-runner-docker.timer`, 04:30 | Containers parados do runner há 24 h; imagens criadas há mais de 72 h e sem container; build cache de 72 h; volumes de cache do runner sem uso há 7 dias. Depois roda a pressão |
| `pressao` | `limpeza-runner-pressao.timer`, de hora em hora (minuto 15) | Acima de 70% de uso da partição do data-root do Docker, volumes de cache do runner, o parado há mais tempo primeiro, até voltar a 60%. Poupa os usados nas últimas 3 h |

Volume de cache do runner é o que tem nome `runner-*-cache-*` **e** o rótulo `com.gitlab.gitlab-runner.managed=true`.
Volume montado por qualquer container, rodando ou parado, nunca sai. O último uso é o mais novo entre a criação do
volume, o mtime de qualquer entrada e o atime dos arquivos, e um volume que um job acabou de criar não entra como
candidato. Volume fora do padrão, no nome ou no rótulo, não sai: vai para o log como "decisão humana". Os limites são
variáveis de ambiente do script (`DIAS_VOLUME`, `PRESSAO_LIMITE`, `PRESSAO_ALVO`, `POUPA_HORAS`, `DADOS` e outros, no
topo do arquivo).

Limitações conhecidas:

- **Atime tem resolução de um dia.** Com `relatime`, a leitura só move o atime quando ele é anterior ao mtime ou tem
  mais de 24 h; com `noatime`, nunca. O cache que o job só restaurou conta para os 7 dias do modo diário, mas não
  para as 3 h da pressão: sob pressão, um cache lido há pouco pode sair. O custo é o job seguinte refazer o cache.
- **Imagem e build cache podem sair entre o pull e o container.** A limpeza de imagens e a do build cache não sabem
  que um job acabou de baixar uma imagem antiga: se rodarem entre o pull e a criação do container, o job falha por
  imagem ausente e precisa ser repetido. A janela é pequena às 04:30, mas o `Persistent=true` do timer diário dispara
  a rotina no boot, quando o runner já está pegando jobs.

### Limpeza da máquina de dev

`limpeza-docker-dev.sh`, instalado como `~/.local/bin/limpeza-docker-dev`, roda às 04:30 pelo timer de usuário
`limpeza-docker-dev.timer` e só apaga o que é seguro numa máquina com projetos parados:

- imagem sem tag (dangling);
- build cache sem uso há 30 dias e o que passar de 20 GB (o compartilhado com imagem só sai com a imagem);
- container parado há 30 dias sem nada na camada gravável (`docker rm` sem `-v`: o volume fica).

Imagem com tag sem container, volume sem container e container parado que ficou vão para
`~/.local/state/limpeza-docker-dev/pendentes.txt`, reescrito a cada rodada, para decisão humana: podem ser banco ou
stack de um projeto parado. O log é `~/.local/state/limpeza-docker-dev/limpeza.log`.

### Alarme de disco

O alarme roda a cada 15 minutos e mede uma montagem: `/` no Linux, `/System/Volumes/Data` no macOS, `C:` no Windows.
Ele vira issue **confidencial** no `evocode-ia/plataforma/engineering` (projeto 107), atribuída ao dono, uma por
máquina, com o título `Alarme de disco: <máquina>`:

| Uso do disco | O que acontece |
|---|---|
| 75% | **Aviso**: abre a issue (`tipo::relato`, `produto::plataforma`), ou comenta na que estiver aberta |
| 85% | **Acionável**: comenta e põe `prioridade::P2`; enquanto ficar acima, comenta de novo uma vez por dia |
| Abaixo de 80%, vindo de acionável | Comenta e tira `prioridade::P2` |
| Abaixo de 70% | Comenta "Normalizado" e fecha a issue, tirando as etiquetas de etapa (`Em andamento`, `Em validação`, `Bloqueado`) |

Entre 70% e 75%, e entre 80% e 85% para quem já está acionável, o nível anterior se mantém (histerese), para a issue não
abrir e fechar nem o P2 ligar e desligar a cada rodada. O texto da issue traz o `df` da montagem e onde ficam a limpeza
e o log da máquina (variável `LIMPEZA` ou parâmetro `-Limpeza`). Se a medida do disco ou a API do GitLab falha, o estado
não avança e a próxima rodada tenta de novo: uma falha da API nunca passa por issue fechada. A falha fica no journal, no
`alarme-disco.log` do Mac ou no resultado da tarefa agendada.

O token é um token de **projeto** do engineering, um por máquina, com nome `alarme-disco <máquina>`, papel Reporter,
escopo `api` e validade de um ano. Ele fica só na máquina, num arquivo legível apenas pelo dono do processo, e é
lido para um arquivo temporário de cabeçalho: nunca aparece na linha de comando nem no `ps`. O estado
(`<nível> <iid> <último aviso>`) fica ao lado:

| Máquina | Token | Estado | Roda como |
|---|---|---|---|
| Linux, sistema | `/etc/alarme-disco/token` (root, 600) | `/var/lib/alarme-disco/estado` | root, `alarme-disco.timer` de sistema |
| Linux, usuário | `~/.config/alarme-disco/token` (600) | `~/.local/state/alarme-disco/estado` | timer de usuário, com linger |
| macOS | `~/.config/alarme-disco/token` (600) | `~/.local/state/alarme-disco/estado` | LaunchAgent `cloud.evocode.alarme-disco` |
| Windows | `C:\ProgramData\alarme-disco\token` (só SYSTEM e Administradores) | `C:\ProgramData\alarme-disco\estado` | tarefa agendada `Alarme de disco`, como SYSTEM |

Os tokens vencem em um ano; o lembrete de renovação é uma issue do engineering. Para renovar sem trocar a
configuração: `POST /projects/107/access_tokens/<id>/rotate` com `expires_at`, gravar o token novo como abaixo e rodar
o alarme uma vez na máquina.

### Instalar numa máquina nova

**1. Token.** Crie no engineering (**Settings → Access tokens**, ou `POST /projects/107/access_tokens`) com nome
`alarme-disco <máquina>`, papel Reporter, escopo `api` e validade de um ano, e grave na máquina sem passar pela tela
nem pelo histórico do shell: o `read -s` não ecoa e o `printf` é embutido do bash, fora do `ps`.

Linux, alarme de sistema:

```bash
sudo install -d -m 700 /etc/alarme-disco && sudo install -m 600 /dev/null /etc/alarme-disco/token
read -rsp 'Token: ' T && echo && printf '%s' "$T" | sudo tee /etc/alarme-disco/token >/dev/null; unset T
```

Linux de usuário e macOS:

```bash
mkdir -p ~/.config/alarme-disco && chmod 700 ~/.config/alarme-disco
read -rsp 'Token: ' T && echo && (umask 077 && printf '%s' "$T" >~/.config/alarme-disco/token); unset T
```

Windows, em PowerShell como administrador. O `icacls` usa os SIDs (`S-1-5-18` = SYSTEM, `S-1-5-32-544` =
Administradores) porque os nomes mudam com o idioma do Windows: no pt-BR, `SYSTEM` e `Administrators` não existem, o
`icacls` falha e a pasta continua herdando a permissão de leitura do grupo Usuários. Por isso a saída fica na tela e o
erro para o bloco antes de gravar o token:

```powershell
$d = 'C:\ProgramData\alarme-disco'
New-Item -ItemType Directory -Force -Path $d | Out-Null
icacls $d /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'
if ($LASTEXITCODE) { throw 'icacls falhou: o token não foi gravado' }
$s = Read-Host 'Token' -AsSecureString
[IO.File]::WriteAllText("$d\token", [Net.NetworkCredential]::new('', $s).Password); Remove-Variable s
icacls "$d\token"   # só SYSTEM (SISTEMA) e Administradores, sem Usuários
```

**2. Scripts e agendamento.** As unidades e o plist trazem o nome da máquina (`MAQUINA`) e o texto `LIMPEZA` das
máquinas atuais: numa máquina nova, ajuste os dois antes de instalar. Sem `MAQUINA`, o script usa `hostname -s`.

Runner docker (como `srv-evo-gitlab-runner-01`), limpeza e alarme de sistema:

```bash
sudo install -m 755 infra/gitlab-runner-docker/limpeza-runner-docker.sh /usr/local/sbin/limpeza-runner-docker
sudo install -m 755 infra/alarme-disco/alarme-disco.sh /usr/local/sbin/alarme-disco
sudo install -m 644 infra/gitlab-runner-docker/limpeza-runner-{docker,pressao}.{service,timer} \
  infra/alarme-disco/sistema/alarme-disco.service infra/alarme-disco/alarme-disco.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now limpeza-runner-docker.timer limpeza-runner-pressao.timer alarme-disco.timer
sudo systemctl start alarme-disco.service && journalctl -u alarme-disco.service -n 5
```

Máquina de dev (como `srv-evo-build-01`), tudo como o usuário, com linger para os timers rodarem sem sessão aberta:

```bash
install -D -m 755 infra/maquina-dev/limpeza-docker-dev.sh ~/.local/bin/limpeza-docker-dev
install -D -m 755 infra/alarme-disco/alarme-disco.sh ~/.local/bin/alarme-disco
mkdir -p ~/.config/systemd/user
install -m 644 infra/maquina-dev/limpeza-docker-dev.{service,timer} infra/alarme-disco/usuario/alarme-disco.service \
  infra/alarme-disco/alarme-disco.timer ~/.config/systemd/user/
sudo loginctl enable-linger "$(id -un)"
systemctl --user daemon-reload && systemctl --user enable --now limpeza-docker-dev.timer alarme-disco.timer
systemctl --user start alarme-disco.service && journalctl --user -u alarme-disco.service -n 5
```

macOS (como `mac-evo-build-01`), no usuário do runner:

```bash
install -m 755 infra/alarme-disco/alarme-disco.sh ~/gitlab-runner/alarme-disco.sh
sed "s#HOME_DO_USUARIO#$HOME#g" infra/alarme-disco/cloud.evocode.alarme-disco.plist \
  >~/Library/LaunchAgents/cloud.evocode.alarme-disco.plist
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/cloud.evocode.alarme-disco.plist
tail -n 5 ~/gitlab-runner/alarme-disco.log
```

Windows (como `win-evo-build-01`), em PowerShell como administrador, com o repositório copiado para a máquina. O
`alarme-disco.ps1` é para o PowerShell 5.1 e **precisa do BOM UTF-8** que o arquivo do repositório já tem: sem ele, o
5.1 lê o script como ANSI e os acentos quebram o texto da issue. Copie o arquivo como está, sem abrir e salvar de
novo num editor.

```powershell
Copy-Item infra\alarme-disco\alarme-disco.ps1 C:\GitLab-Runner\alarme-disco.ps1 -Force
$acao = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\GitLab-Runner\alarme-disco.ps1'
$gat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 15)
$cfg = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'Alarme de disco' -Action $acao -Trigger $gat -Settings $cfg -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
Start-ScheduledTask -TaskName 'Alarme de disco'; Start-Sleep 15
(Get-ScheduledTaskInfo -TaskName 'Alarme de disco').LastTaskResult   # 0 = ok
```

O nome da máquina e o texto da limpeza no Windows são os padrões dos parâmetros (`-Maquina`, `-Limpeza`): numa
máquina nova, passe os dois no `-Argument` da tarefa.

**3. Conferir.** Com o disco abaixo de 75%, a primeira rodada não abre issue: sai com 0 e grava `0 - 0` no arquivo
de estado. Token errado ou sem acesso aparece só quando o disco passa de 75%, então confira o token antes, com
`curl -sS -o /dev/null -w '%{http_code}\n' -H @<(printf 'PRIVATE-TOKEN: %s' "$(cat ARQUIVO_DO_TOKEN)") https://gitlab.evocode.cloud/api/v4/projects/107`
(200 = ok). No Windows, `icacls C:\ProgramData\alarme-disco\token` mostra só SYSTEM (no pt-BR,
`AUTORIDADE NT\SISTEMA`) e Administradores (`BUILTIN\Administradores`). Se aparecer `Usuários` ou `Users`, rode de
novo o `icacls` da pasta acima e depois `icacls "C:\ProgramData\alarme-disco\*" /reset`, que refaz a permissão dos
arquivos a partir da pasta.

## Custo

Runner próprio não consome minutos do GitHub hoje. O GitHub chegou a anunciar uma taxa por minuto e a adiou; confira
a página de preços antes de planejar em cima disso. O orçamento de Actions da organização bloqueia o uso ao atingir
o teto, e **ao bater o teto o Actions pode parar para toda a organização**.
