"""Testa os jobs do Trivy do security-scan, de ponta a ponta.

Roda o `script` de `trivy:dependencias` e de `trivy:imagem`, como está no
YAML, sobre diretórios temporários, e confere se o job aprova ou reprova e se
deixa os artefatos. As entradas valem o padrão; as que o caso muda vêm como
variável do job, que é como chegam na CI.

Precisa de PyYAML, rede (release do Trivy, base de vulnerabilidades e uma
imagem pública) e, para instalar o Trivy, curl, tar e root: o passo de
instalação do componente também é exercitado, uma vez. A base fica em
TRIVY_TESTE_CACHE (padrão: .cache/trivy-teste), para a segunda rodada não
baixar de novo.
"""
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

import yaml

COMPONENTE = "templates/security-scan.yml"
CACHE = os.path.abspath(os.environ.get("TRIVY_TESTE_CACHE", ".cache/trivy-teste"))
# Imagem pública pequena; o teste confere o fluxo (artefatos e código de
# saída coerente com o relatório), não que ela esteja limpa.
IMAGEM = "alpine:3.24.4"


def lockfile(versao):
    """package-lock.json mínimo com o lodash numa versão."""
    return json.dumps({
        "name": "teste", "version": "1.0.0", "lockfileVersion": 3, "requires": True,
        "packages": {
            "": {"name": "teste", "version": "1.0.0", "dependencies": {"lodash": versao}},
            "node_modules/lodash": {
                "version": versao,
                "resolved": f"https://registry.npmjs.org/lodash/-/lodash-{versao}.tgz",
            },
        },
    }, indent=2)


def job(nome):
    """Passos e variáveis do job, com as entradas no valor padrão."""
    spec, corpo = yaml.safe_load_all(pathlib.Path(COMPONENTE).read_text(encoding="utf-8"))
    entradas = spec["spec"]["inputs"]

    def padrao(achado):
        valor = entradas[achado.group(1)].get("default", "")
        return str(valor).lower() if isinstance(valor, bool) else str(valor)

    troca = lambda texto: re.sub(r"\$\[\[\s*inputs\.([\w-]+)\s*\]\]", padrao, texto)
    base, definicao = corpo[".security-scan-trivy"], corpo[nome]
    variaveis = {}
    for nome_var, valor in {**base["variables"], **definicao.get("variables", {})}.items():
        variaveis[nome_var] = troca(valor["value"] if isinstance(valor, dict) else valor)
    return [troca(passo) for passo in definicao["script"]], variaveis


def separa(passos):
    instalacao = [p for p in passos if "apk add" in p or "trivy.tar.gz" in p]
    return instalacao, [p for p in passos if p not in instalacao]


def rodar(passos, variaveis, arquivos, extra=None):
    """Roda o job num diretório com os arquivos dados; devolve código, log e o diretório."""
    pasta = tempfile.mkdtemp(prefix="security-scan-")
    for nome, texto in arquivos.items():
        pathlib.Path(pasta, nome).write_text(texto, encoding="utf-8")
    ambiente = {k: v for k, v in os.environ.items()
                if not k.startswith(("CI_", "TRIVY_", "SCAN_"))}
    ambiente |= variaveis | (extra or {})
    ambiente["CI_PROJECT_DIR"] = pasta
    ambiente["CI_COMMIT_SHA"] = "0123456789abcdef0123456789abcdef01234567"
    ambiente["SCAN_CACHE"] = CACHE
    feito = subprocess.run(["sh", "-e", "-c", "\n".join(passos)],
                           cwd=pasta, env=ambiente, capture_output=True, text=True)
    return feito.returncode, feito.stdout + feito.stderr, pathlib.Path(pasta)


def vulnerabilidades(relatorio, severidade, so_corrigivel):
    ids = set()
    for resultado in json.loads(relatorio.read_text(encoding="utf-8")).get("Results") or []:
        for v in resultado.get("Vulnerabilities") or []:
            if v["Severity"] in severidade and (v.get("FixedVersion") or not so_corrigivel):
                ids.add(v["VulnerabilityID"])
    return ids


def componentes(sbom):
    dados = json.loads(sbom.read_text(encoding="utf-8"))
    assert dados.get("bomFormat") == "CycloneDX", "SBOM não é CycloneDX"
    return {c.get("name") for c in dados.get("components") or []}


falhas = []


def confere(nome, condicao, detalhe=""):
    print(f"{'ok   ' if condicao else 'FALHA'} {nome}")
    if not condicao:
        falhas.append(f"{nome}: {detalhe}")


dependencias, variaveis_dep = job("trivy:dependencias")
instalacao, dependencias = separa(dependencias)
subprocess.run(["sh", "-e", "-c", "\n".join(instalacao)], check=True, env=os.environ | variaveis_dep)

# 1. Lockfile sem vulnerabilidade conhecida: aprova e deixa os dois artefatos.
codigo, log, pasta = rodar(dependencias, variaveis_dep, {"package-lock.json": lockfile("4.17.21")})
confere("dependências limpas aprovam", codigo == 0, log[-2000:])
sbom, relatorio = pasta / "sbom-repositorio.cdx.json", pasta / "trivy-dependencias.json"
confere("SBOM do repositório em CycloneDX, com o pacote",
        sbom.exists() and "lodash" in componentes(sbom), log[-2000:])
confere("relatório JSON das dependências", relatorio.exists(), log[-2000:])

# 2. lodash 4.17.11: CVE crítica com correção (protótipo, corrigida na 4.17.12).
codigo, log, pasta = rodar(dependencias, variaveis_dep, {"package-lock.json": lockfile("4.17.11")})
criticas = vulnerabilidades(pasta / "trivy-dependencias.json", {"CRITICAL"}, True)
confere("o relatório acha CVE crítica corrigível no lodash 4.17.11", bool(criticas), log[-2000:])
confere("CVE crítica corrigível reprova", codigo == 1, log[-2000:])
confere("o artefato fica mesmo com o job reprovado",
        (pasta / "sbom-repositorio.cdx.json").exists() and (pasta / "trivy-dependencias.json").exists())
altas = vulnerabilidades(pasta / "trivy-dependencias.json", {"HIGH"}, False)
confere("o relatório traz também o que não reprova (HIGH)", bool(altas), "nenhuma HIGH no lodash 4.17.11")

# 3. Exceção conferida no .trivyignore do projeto: aprova.
ignora = "".join(f"{i}\n" for i in sorted(criticas))
codigo, log, _ = rodar(dependencias, variaveis_dep,
                       {"package-lock.json": lockfile("4.17.11"), ".trivyignore": ignora})
confere(".trivyignore com as críticas aprova", codigo == 0, log[-2000:])

# 4. Severidade mais larga reprova o que o padrão deixa passar.
codigo, log, _ = rodar(dependencias, variaveis_dep,
                       {"package-lock.json": lockfile("4.17.11"), ".trivyignore": ignora},
                       {"SCAN_SEVERITY": "HIGH,CRITICAL"})
confere("severity HIGH,CRITICAL reprova HIGH", codigo == 1, log[-2000:])

# 5. Sem lockfile nenhum: aprova (repositório sem dependência declarada).
codigo, log, pasta = rodar(dependencias, variaveis_dep, {"README.md": "teste\n"})
confere("repositório sem lockfile aprova", codigo == 0 and (pasta / "sbom-repositorio.cdx.json").exists(),
        log[-2000:])

# 6. trivy:imagem numa imagem pública, com $SHA7 na referência resolvido.
imagem, variaveis_img = job("trivy:imagem")
instalacao, imagem = separa(imagem)
# A instalação do job de imagem traz o envsubst (gettext), que o outro não usa.
subprocess.run(["sh", "-e", "-c", "\n".join(instalacao)], check=True, env=os.environ | variaveis_img)
codigo, log, pasta = rodar(imagem, variaveis_img, {}, {"SCAN_IMAGE_REF": IMAGEM})
relatorio, sbom = pasta / "trivy-imagem.json", pasta / "sbom-imagem.cdx.json"
confere("imagem: SBOM em CycloneDX com pacotes do sistema",
        sbom.exists() and "musl" in componentes(sbom), log[-2000:])
esperado = 1 if relatorio.exists() and vulnerabilidades(relatorio, {"CRITICAL"}, True) else 0
confere("imagem: código de saída coerente com o relatório", relatorio.exists() and codigo == esperado,
        log[-2000:])

codigo, log, _ = rodar(imagem, variaveis_img, {}, {"SCAN_IMAGE_REF": "alpine:sha-$SHA7-nao-existe"})
confere("imagem: $SHA7 resolvido na referência", "alpine:sha-0123456-nao-existe" in log, log[-2000:])
confere("imagem que não existe reprova com a dica das rules",
        codigo == 1 and "mesmas rules do job que publica" in log, log[-2000:])

codigo, log, _ = rodar(imagem, variaveis_img, {}, {"SCAN_IMAGE_REF": "$CI_REGISTRY_IMAGE:prod-$SHA7"})
confere("imagem: variável vazia na referência reprova antes de buscar",
        codigo == 1 and "veio vazia" in log, log[-2000:])

for falha in falhas:
    print(falha, file=sys.stderr)
sys.exit(1 if falhas else 0)
