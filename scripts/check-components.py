"""Valida os componentes de CI/CD em templates/.

Para cada templates/*.yml confere:
  - dois documentos YAML (o `spec` e o corpo), os dois válidos;
  - `spec.inputs` com descrição em cada entrada;
  - todo `$[[ inputs.x ]]` usado no corpo declarado no `spec`;
  - toda entrada declarada usada em algum lugar (entrada morta engana quem lê).

Sai com 1 se algum componente falhar.
"""
import pathlib
import re
import sys

import yaml

USO = re.compile(r"\$\[\[\s*inputs\.([A-Za-z0-9_-]+)")
falhas = []

for arquivo in sorted(pathlib.Path("templates").glob("*.yml")):
    texto = arquivo.read_text(encoding="utf-8")
    try:
        documentos = list(yaml.safe_load_all(texto))
    except yaml.YAMLError as erro:
        falhas.append(f"{arquivo}: YAML inválido: {erro}")
        continue
    if len(documentos) != 2 or not all(isinstance(d, dict) for d in documentos):
        falhas.append(f"{arquivo}: esperava dois documentos (spec e corpo)")
        continue
    entradas = (documentos[0].get("spec") or {}).get("inputs") or {}
    for nome, definicao in entradas.items():
        if not isinstance(definicao, dict) or not definicao.get("description"):
            falhas.append(f"{arquivo}: a entrada `{nome}` não tem description")
    corpo = texto.split("\n---\n", 1)[1] if "\n---\n" in texto else ""
    usadas = set(USO.findall(corpo))
    for nome in sorted(usadas - set(entradas)):
        falhas.append(f"{arquivo}: `$[[ inputs.{nome} ]]` usado e não declarado")
    for nome in sorted(set(entradas) - usadas):
        falhas.append(f"{arquivo}: a entrada `{nome}` é declarada e nunca usada")
    print(f"{arquivo}: {len(entradas)} entradas, {len(usadas)} usadas")

for falha in falhas:
    print(falha, file=sys.stderr)
sys.exit(1 if falhas else 0)
