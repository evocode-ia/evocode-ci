"""Testa o job do registry-cleanup de ponta a ponta, contra uma API simulada.

Roda o `script` do componente, como está no YAML, apontando CI_API_V4_URL para
um servidor HTTP local que imita a API do registry do GitLab (repositórios,
tags paginadas, detalhe com created_at e DELETE). Confere o que o job apagou,
o que deixou e quando reprova.

Precisa de PyYAML, sh, curl e jq.
"""
import json
import os
import pathlib
import re
import subprocess
import sys
import threading
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import yaml

TOKEN = "token-de-teste"
INICIO = datetime(2026, 12, 1, 12, 0, tzinfo=timezone.utc)


def script():
    """Passos e variáveis do job, com as entradas no valor padrão."""
    arquivo = pathlib.Path(__file__).resolve().parent.parent / "templates" / "registry-cleanup.yml"
    spec, corpo = yaml.safe_load_all(arquivo.read_text(encoding="utf-8"))
    entradas = spec["spec"]["inputs"]

    def padrao(achado):
        return str(entradas[achado.group(1)].get("default", ""))

    troca = lambda texto: re.sub(r"\$\[\[\s*inputs\.([\w-]+)\s*\]\]", padrao, texto)
    (job,) = corpo.values()
    variaveis = {}
    for nome, valor in job["variables"].items():
        variaveis[nome] = troca(valor["value"] if isinstance(valor, dict) else str(valor))
    return [troca(passo) for passo in job["script"]], variaveis


class Registry:
    """Estado da API simulada: {id: (caminho, {tag: created_at ou None})}."""

    def __init__(self, repositorios, recusar=(), status_token=200, quebrar=(), sumir=()):
        self.repositorios = repositorios
        self.recusar = set(recusar)
        self.quebrar = set(quebrar)  # tags cujo GET de detalhe responde 500
        self.sumir = set(sumir)  # tags listadas que o DELETE já não acha (404)
        self.status_token = status_token
        self.apagadas = []
        self.trava = threading.Lock()

    def restantes(self, repo):
        return sorted(self.repositorios[repo][1])


def servidor(registry):
    class Api(BaseHTTPRequestHandler):
        def log_message(self, *argumentos):
            pass

        def responde(self, codigo, dados=None):
            corpo = json.dumps(dados).encode() if dados is not None else b""
            self.send_response(codigo)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(corpo)))
            self.end_headers()
            self.wfile.write(corpo)

        def rota(self):
            if self.headers.get("JOB-TOKEN") != TOKEN:
                return None, None, 401
            if registry.status_token != 200:
                return None, None, registry.status_token
            url = urlparse(self.path)
            partes = url.path.split("/")
            # /api/v4/projects/1/registry/repositories[/<id>/tags[/<tag>]]
            return partes[7:], parse_qs(url.query), 200

        def pagina(self, itens, consulta):
            por_pagina = int(consulta.get("per_page", ["20"])[0])
            numero = int(consulta.get("page", ["1"])[0])
            return itens[(numero - 1) * por_pagina : numero * por_pagina]

        def do_GET(self):
            resto, consulta, codigo = self.rota()
            if codigo != 200:
                return self.responde(codigo, {"message": "401 Unauthorized"})
            if not resto:
                itens = [{"id": i, "path": caminho} for i, (caminho, _) in sorted(registry.repositorios.items())]
                return self.responde(200, self.pagina(itens, consulta))
            repo = int(resto[0])
            caminho, tags = registry.repositorios[repo]
            if len(resto) == 2:
                itens = [{"name": nome, "path": f"{caminho}:{nome}"} for nome in sorted(tags)]
                return self.responde(200, self.pagina(itens, consulta))
            nome = resto[2]
            if nome in registry.quebrar:
                return self.responde(500, {"message": "500 Internal Server Error"})
            if nome not in tags:
                return self.responde(404, {"message": "404 Tag Not Found"})
            return self.responde(200, {"name": nome, "created_at": tags[nome]})

        def do_DELETE(self):
            resto, _, codigo = self.rota()
            if codigo != 200:
                return self.responde(codigo)
            repo, nome = int(resto[0]), resto[2]
            if nome in registry.recusar:
                return self.responde(403, {"message": "403 Forbidden"})
            if nome in registry.sumir:
                registry.repositorios[repo][1].pop(nome, None)
                return self.responde(404, {"message": "404 Tag Not Found"})
            with registry.trava:
                if registry.repositorios[repo][1].pop(nome, "ausente") == "ausente":
                    return self.responde(404)
                registry.apagadas.append(nome)
            return self.responde(200)

    http = ThreadingHTTPServer(("127.0.0.1", 0), Api)
    threading.Thread(target=http.serve_forever, daemon=True).start()
    return http


def quando(horas, fuso="+00:00"):
    """created_at `horas` depois do INICIO, escrito no fuso pedido."""
    momento = INICIO + timedelta(hours=horas)
    if fuso == "Z":
        return momento.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
    sinal = 1 if fuso[0] == "+" else -1
    deslocamento = timedelta(hours=int(fuso[1:3]), minutes=int(fuso[4:6])) * sinal
    return (momento + deslocamento).strftime("%Y-%m-%dT%H:%M:%S") + fuso


def sha(n):
    return f"{n:07x}"


def rodar(registry, **entradas):
    passos, variaveis = script()
    mapa = {"keep": "LIMPEZA_MANTER", "prefixes": "LIMPEZA_PREFIXOS", "preserve": "LIMPEZA_PRESERVAR", "dry_run": "LIMPEZA_SIMULAR"}
    for chave, valor in entradas.items():
        variaveis[mapa[chave]] = valor
    http = servidor(registry)
    try:
        ambiente = {k: v for k, v in os.environ.items() if not k.startswith(("CI_", "LIMPEZA_"))}
        ambiente |= variaveis
        ambiente |= {
            "CI_API_V4_URL": f"http://127.0.0.1:{http.server_port}/api/v4",
            "CI_PROJECT_ID": "1",
            "CI_JOB_TOKEN": TOKEN,
        }
        feito = subprocess.run(["sh", "-c", "\n".join(passos)], env=ambiente, capture_output=True, text=True, timeout=120)
        return feito.returncode, feito.stdout + feito.stderr
    finally:
        http.shutdown()


falhas = []


def confere(nome, condicao, saida):
    if condicao:
        print(f"ok   {nome}")
    else:
        falhas.append(nome)
        print(f"FALHA {nome}\n{saida}")


def projeto_padrao():
    tags = {f"prod-{sha(i)}": quando(i * 10) for i in range(1, 9)}  # 8 prod-
    tags |= {f"hml-{sha(100 + i)}": quando(i * 10 + 1) for i in range(1, 8)}  # 7 hml-
    tags |= {"sha-0abcdef": quando(1), "v1.0.0": quando(2), "latest": quando(3), "prod-feature": quando(4)}
    tags["prod-ddddddd"] = None  # sem data, no meio das prod-: fica e não ocupa vaga
    return Registry({7: ("grupo/app", tags), 8: ("grupo/app/buildcache", {"app": quando(5), "prod-1234567": None})})


# 1. Guarda as 5 mais novas de cada prefixo; o resto do registry fica.
r = projeto_padrao()
codigo, saida = rodar(r)
esperadas = {f"prod-{sha(i)}" for i in (1, 2, 3)} | {f"hml-{sha(101)}", f"hml-{sha(102)}"}
confere("guarda 5 de cada prefixo", codigo == 0 and set(r.apagadas) == esperadas and "Tags apagadas: 5." in saida, saida)
confere("tag sem data no meio fica e aparece no resumo", "prod-ddddddd" in r.restantes(7)
        and "ATENÇÃO: sem data" in saida and "grupo/app:prod-ddddddd" in saida, saida)
confere("não toca em sha-, v*, latest, prod-feature nem buildcache", codigo == 0 and
        {"sha-0abcdef", "v1.0.0", "latest", "prod-feature"} <= set(r.restantes(7)) and r.restantes(8) == ["app", "prod-1234567"], saida)
confere("tag sem data fica, com aviso", "prod-1234567 — sem data de criação legível: fica." in saida, saida)

# 2. A ordem é pela data com fuso, não pelo texto: 23:30-03:00 é mais nova que 01:00+00:00 do dia seguinte.
tags = {f"prod-{sha(i)}": quando(i) for i in range(1, 5)}
tags["prod-aaaaaaa"] = quando(50, "-03:00")  # a mais nova, escrita com dia/hora "menores"
tags["prod-bbbbbbb"] = quando(0.5, "+05:30")  # a mais antiga, escrita com hora "maior"
tags["prod-ccccccc"] = quando(3.5, "Z")
r = Registry({1: ("app", tags)})
codigo, saida = rodar(r, prefixes="prod")
confere("ordena pela data com fuso", codigo == 0 and set(r.apagadas) == {"prod-bbbbbbb", f"prod-{sha(1)}"}
        and "prod-aaaaaaa" in r.restantes(1), saida)

# 3. Paginação: 130 hml- ficam 5.
r = Registry({3: ("app", {f"hml-{sha(i)}": quando(i) for i in range(130)})})
codigo, saida = rodar(r)
confere("paginação acima de 100 tags", codigo == 0 and r.restantes(3) == sorted(f"hml-{sha(i)}" for i in range(125, 130)), saida)

# 4. dry-run não apaga.
r = projeto_padrao()
codigo, saida = rodar(r, dry_run="true")
confere("dry-run não apaga", codigo == 0 and r.apagadas == [] and saida.count("sairia") == 5 and "Simulação" in saida, saida)

# 5. preserve protege e não ocupa vaga.
r = projeto_padrao()
codigo, saida = rodar(r, preserve=f"^prod-{sha(1)}$")
confere("preserve protege a tag casada", codigo == 0 and f"prod-{sha(1)}" in r.restantes(7)
        and set(r.apagadas) == {f"prod-{sha(2)}", f"prod-{sha(3)}", f"hml-{sha(101)}", f"hml-{sha(102)}"}, saida)

# 5b. Prefixo repetido conta uma vez só.
r = projeto_padrao()
codigo, saida = rodar(r, prefixes="prod prod")
confere("prefixo repetido conta uma vez", codigo == 0 and set(r.apagadas) == {f"prod-{sha(i)}" for i in (1, 2, 3)}, saida)

# 5c. Exatamente 100 tags: a página 2 vem vazia e a conta fecha.
r = Registry({4: ("app", {f"hml-{sha(i)}": quando(i) for i in range(100)})})
codigo, saida = rodar(r)
confere("exatamente 100 tags", codigo == 0 and r.restantes(4) == sorted(f"hml-{sha(i)}" for i in range(95, 100)), saida)

# 5d. DELETE que já não acha a tag (404) não é erro.
r = projeto_padrao()
r.sumir = {f"prod-{sha(1)}"}
codigo, saida = rodar(r)
confere("DELETE 404 não reprova", codigo == 0 and "(já não existia)" in saida and "Tags apagadas: 4." in saida, saida)

# 5e. Erro da API no meio: o repositório afetado fica intacto e o job reprova.
r = projeto_padrao()
r.repositorios[9] = ("grupo/app/outro", {f"prod-{sha(200 + i)}": quando(i) for i in range(8)})
r.quebrar = {f"prod-{sha(203)}"}
codigo, saida = rodar(r)
confere("erro da API no meio reprova sem apagar no repositório afetado", codigo == 1 and "HTTP 500" in saida
        and len(r.restantes(9)) == 8 and set(r.apagadas) == esperadas, saida)

# 6. Remoção recusada reprova o job, nomeia a tag e as outras seguem.
r = projeto_padrao()
r.recusar = {f"prod-{sha(1)}"}
codigo, saida = rodar(r)
confere("remoção recusada reprova e as outras saem", codigo == 1 and f"grupo/app:prod-{sha(1)}" in saida
        and len(r.apagadas) == 4, saida)

# 7. Token recusado: mensagem legível e nada apagado.
r = projeto_padrao()
r.status_token = 403
codigo, saida = rodar(r)
confere("token recusado explica e para", codigo == 1 and "Developer ou mais" in saida and r.apagadas == [], saida)

# 8. Entradas inválidas param antes de chamar a API.
for nome, entradas, trecho in [
    ("keep zero", {"keep": "0"}, "de 1 a 999"),
    ("keep não numérico", {"keep": "cinco"}, "de 1 a 999"),
    ("keep com zero à esquerda (octal)", {"keep": "010"}, "de 1 a 999"),
    ("keep enorme (estouro)", {"keep": "18446744073709551615"}, "de 1 a 999"),
    ("keep acima de 999", {"keep": "1000"}, "de 1 a 999"),
    ("keep negativo", {"keep": "-5"}, "de 1 a 999"),
    ("prefixo com hífen", {"prefixes": "prod-"}, "Prefixo inválido"),
    ("preserve inválida", {"preserve": "prod-("}, "não é uma expressão regular válida"),
]:
    r = projeto_padrao()
    codigo, saida = rodar(r, **entradas)
    confere(nome, codigo == 1 and trecho in saida and r.apagadas == [], saida)

# 9. Projeto sem registry não é erro.
codigo, saida = rodar(Registry({}))
confere("projeto sem registry passa", codigo == 0 and "não tem repositório" in saida, saida)

print(f"\n{len(falhas)} falha(s)" if falhas else "\ntudo certo")
sys.exit(1 if falhas else 0)
