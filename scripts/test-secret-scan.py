"""Testa o job `segredos` do secret-scan e do laravel-ci, de ponta a ponta.

Roda o `script` de cada componente, como está no YAML, sobre repositórios
temporários, e confere se o job aprova ou reprova. Todo valor aqui é falso, e
as URLs são montadas em partes para a varredura deste repositório não acusar
o próprio teste.

Precisa de git, PyYAML e, para instalar o gitleaks, curl, tar e root (o passo
de instalação do componente também é exercitado, uma vez).
"""
import os
import pathlib
import re
import subprocess
import sys
import tempfile

import yaml

FALSA = "Zq8xTn4v" + "Lw2RkP"
REGRA = "database-url-password"
PADRAO = "generic-api-key"
ZERO = "0" * 40


def url(esquema="postgresql", senha=FALSA, usuario="app"):
    return f"{esquema}:" + f"//{usuario}:{senha}@db.invalid:5432/app"


def ini(valor):
    return f"[alembic]\nsqlalchemy.url = {valor}\n"


def script(arquivo):
    """Passos do job `segredos`, com as entradas no valor padrão."""
    spec, corpo = yaml.safe_load_all(pathlib.Path(arquivo).read_text(encoding="utf-8"))
    entradas = spec["spec"]["inputs"]

    def padrao(achado):
        return str(entradas[achado.group(1)].get("default", ""))

    job = corpo["segredos"]
    troca = lambda texto: re.sub(r"\$\[\[\s*inputs\.([\w-]+)\s*\]\]", padrao, texto)
    variaveis = {nome: troca(valor) for nome, valor in job["variables"].items()}
    return [troca(passo) for passo in job["script"]], variaveis


def git(pasta, *argumentos):
    return subprocess.run(
        ["git", "-c", "user.name=teste", "-c", "user.email=teste@example.invalid", *argumentos],
        cwd=pasta, check=True, capture_output=True, text=True,
    ).stdout.strip()


def rodar(passos, variaveis, commits):
    """Cria um repositório com um commit por dicionário e roda o job nele.

    O primeiro commit faz o papel de CI_COMMIT_BEFORE_SHA quando há mais de um.
    """
    with tempfile.TemporaryDirectory() as pasta:
        git(pasta, "init", "--quiet")
        shas = []
        for arquivos in commits:
            for nome, texto in arquivos.items():
                pathlib.Path(pasta, nome).write_text(texto, encoding="utf-8")
            git(pasta, "add", "--all")
            git(pasta, "commit", "--quiet", "--allow-empty", "--message", "teste")
            shas.append(git(pasta, "rev-parse", "HEAD"))
        ambiente = {k: v for k, v in os.environ.items() if not k.startswith(("CI_", "GITLEAKS"))}
        ambiente |= variaveis
        ambiente["CI_PROJECT_DIR"] = pasta
        ambiente["CI_COMMIT_BEFORE_SHA"] = shas[0] if len(shas) > 1 else ZERO
        feito = subprocess.run(
            ["sh", "-e", "-c", "\n".join(passos).replace("--no-banner", "--no-banner --verbose")],
            cwd=pasta, env=ambiente, capture_output=True, text=True,
        )
        return feito.returncode, feito.stdout + feito.stderr


ESTENDE = "[extend]\nuseDefault = true\n"
LIMPO = {"README.md": "teste\n"}

# nome, commits, regras que têm de aparecer (nenhuma = o job aprova)
CASOS = [
    (f"senha em URL {esquema}", [{"a.ini": ini(url(esquema))}], {REGRA})
    for esquema in ("postgres", "postgresql+asyncpg", "mysql+pymysql", "mariadb",
                    "mongodb+srv", "redis", "rediss", "amqp", "amqps")
] + [
    ("URL sem usuário", [{"a.ini": ini(url("redis", usuario=""))}], {REGRA}),
    ("valor padrão de variável", [{"a.ini": ini(url(senha="${DB_PASSWORD:-" + FALSA + "}"))}], {REGRA}),
    ("${VAR}", [{"a.ini": ini(url(senha="${DB_PASSWORD}"))}], set()),
    ("$VAR", [{"a.ini": ini(url(senha="$DB_PASSWORD"))}], set()),
    ("{{ var }}", [{"a.ini": ini(url(senha="{{ db_password }}"))}], set()),
    ("%(VAR)s", [{"a.ini": ini(url(senha="%(DB_PASSWORD)s"))}], set()),
    ("URL sem senha", [{"a.ini": ini("postgresql:" + "//app@db.invalid:5432/app")}], set()),
    ("regra padrão sem .gitleaks.toml", [{"b.ini": f"db_password = {FALSA}\n"}], {PADRAO}),
    ("regras padrão e da casa com .gitleaks.toml do projeto",
     [{".gitleaks.toml": ESTENDE.rstrip("\n"), "a.ini": ini(url()), "b.ini": f"db_password = {FALSA}\n"}],
     {REGRA, PADRAO}),
    ("projeto que já estende por path",
     [{".gitleaks.toml": '[extend]\npath = "base.toml"\n', "base.toml": ESTENDE,
       "a.ini": ini(url()), "b.ini": f"db_password = {FALSA}\n"}],
     {REGRA, PADRAO}),
    ("exceção por caminho no .gitleaks.toml",
     [{".gitleaks.toml": ESTENDE + "[[allowlists]]\npaths = ['''a\\.ini''']\n", "a.ini": ini(url())}], set()),
    ("linha de base no .gitleaksignore",
     [{".gitleaksignore": f"a.ini:{REGRA}:2\n", "a.ini": ini(url())}], set()),
    ("senha que entrou e saiu nos commits novos",
     [LIMPO, {"a.ini": ini(url())}, {"a.ini": ini(url(senha="${DB_PASSWORD}"))}], {REGRA}),
]

falhas = []
blocos = {}
instalado = False
for componente in ("templates/secret-scan.yml", "templates/laravel-ci.yml"):
    passos, variaveis = script(componente)
    blocos[componente] = [p for p in passos if "REGRA_DA_CASA" in p]
    instalacao = [p for p in passos if "apk add" in p or "gitleaks.tar.gz" in p]
    if not instalado:
        subprocess.run(["sh", "-e", "-c", "\n".join(instalacao)], check=True, env=os.environ | variaveis)
        instalado = True
    passos = [p for p in passos if p not in instalacao]
    for nome, commits, esperadas in CASOS:
        codigo, saida = rodar(passos, variaveis, commits)
        achadas = set(re.findall(r"RuleID:\s+(\S+)", saida))
        certo = achadas == esperadas and codigo == (1 if esperadas else 0)
        if FALSA in saida:
            certo = False
            nome += " (o valor apareceu no log)"
        print(f"{'ok   ' if certo else 'FALHA'} {componente}: {nome}")
        if not certo:
            falhas.append(f"{componente}: {nome}: esperava {sorted(esperadas)}, "
                          f"achou {sorted(achadas)}, código {codigo}")

if len(blocos["templates/secret-scan.yml"]) != 1 or len(set(map(tuple, blocos.values()))) != 1:
    falhas.append("a regra da casa tem de existir, igual, no secret-scan.yml e no laravel-ci.yml")

for falha in falhas:
    print(falha, file=sys.stderr)
sys.exit(1 if falhas else 0)
