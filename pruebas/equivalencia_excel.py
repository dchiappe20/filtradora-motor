# -*- coding: utf-8 -*-
"""equivalencia_excel.py — Filtrar Excel de la web = el del escritorio.

Plan de MP Reader web, fase 6d. La web filtra el Excel EN EL NAVEGADOR (el
archivo no sale del PC) con un port a JavaScript de processor.py
(mp-reader-web/lib/reglas.ts, copiado aquí en pruebas/reglas.ts). En Python
`\\b` y `\\w` entienden Unicode y en JavaScript no, así que el port los arma a
mano: esta prueba comprueba que da exactamente lo mismo.

Toma toda la copia (Compra Ágil y Licitaciones), arma el texto de cada fila como
lo hace `processor.filtrar_licitaciones` con un Excel (todas las columnas unidas
con espacios), y aplica TODAS las reglas de todas las empresas más unas de
prueba con casos raros, en Python y en JavaScript. Exige las mismas filas.

Los registros de Actions son públicos: sólo se imprimen totales.
Necesita SUPABASE_URL y SUPABASE_SERVICE_KEY.
"""
import json
import os
import subprocess
import sys
import tempfile

import numpy as np
import pandas as pd
import requests

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import datos_nube  # noqa: E402
import processor  # noqa: E402

URL = os.environ["SUPABASE_URL"].rstrip("/")
CLAVE = os.environ["SUPABASE_SERVICE_KEY"]
H = {"apikey": CLAVE, "Content-Type": "application/json"}
if not CLAVE.startswith("sb_"):
    H["Authorization"] = f"Bearer {CLAVE}"
PAGINA = 1000

# Casos raros que ninguna empresa tiene hoy pero que alguien podría escribir.
RARAS = ["anti-hbs", "(niño, ñandú)", "pingüino", "a_b", "x*y", "*", "12mg", "ü*", "*ción",
         "(tubo-edta, vac.)", "año (2026)", "aguja 21g", "café*", "ñu", "(c++, c#)", "$100",
         "orina?", "[x]", "n°", "(1, 2) ml", "sodio*cloruro"]


def leer_copia(tabla, mapeo):
    cols = list(mapeo.values())
    filas, desde = [], 0
    while True:
        r = requests.get(f"{URL}/rest/v1/{tabla}", headers=H, timeout=60, params={
            "select": ",".join(cols), "empresa_id": "is.null",
            "order": "id", "offset": desde, "limit": PAGINA})
        r.raise_for_status()
        datos = r.json()
        filas.extend(datos)
        if len(datos) < PAGINA:
            break
        desde += PAGINA
    return pd.DataFrame(filas, columns=cols)


def reglas_de_todas():
    r = requests.post(f"{URL}/rest/v1/rpc/bq_reglas_prueba", headers=H, timeout=60, json={})
    r.raise_for_status()
    return sorted({f["texto"] for f in r.json()})


def textos_como_excel(df):
    """Todas las columnas unidas con espacio (filtrar_licitaciones), SIN normalizar."""
    df = df.fillna("")
    cols = list(df.columns)
    serie = df[cols[0]].astype(str).str.cat([df[c].astype(str) for c in cols[1:]], sep=" ")
    return serie.tolist()


def normalizar(t):
    t = t.lower()
    for o, r in {"á": "a", "é": "e", "í": "i", "ó": "o", "ú": "u"}.items():
        t = t.replace(o, r)
    return t


textos = []
for tabla, mapeo in (("compra_agil", datos_nube.MAPEO_COMPRA_AGIL),
                     ("licitaciones", datos_nube.MAPEO_LICITACIONES)):
    t = textos_como_excel(leer_copia(tabla, mapeo))
    print(f"{tabla}: {len(t)} filas")
    textos.extend(t)
reglas = reglas_de_todas() + RARAS
print(f"reglas: {len(reglas)} ({len(RARAS)} de casos raros)")

arr = np.array([normalizar(t) for t in textos], dtype=object)
py = {}
for r in reglas:
    partes = processor._partes_regla(r)
    py[r] = None if not partes else np.flatnonzero(processor._mascara_regla(partes, arr.copy())).tolist()

with tempfile.TemporaryDirectory() as d:
    entrada, salida = os.path.join(d, "datos.json"), os.path.join(d, "js.json")
    with open(entrada, "w", encoding="utf-8") as f:
        json.dump({"textos": textos, "reglas": reglas}, f, ensure_ascii=False)
    subprocess.run(["node", "--experimental-strip-types", "--no-warnings",
                    os.path.join(os.path.dirname(__file__), "reglas_excel.mjs"), entrada, salida], check=True)
    with open(salida, encoding="utf-8") as f:
        js = json.load(f)

malas = 0
for r in reglas:
    a, b = py[r], js.get(r)
    if (a is None) != (b is None) or set(a or []) != set(b or []):
        malas += 1
        print(f"   regla #{reglas.index(r)}: python {len(a or [])} · web {len(b or [])}")
total = sum(len(v or []) for v in py.values())
print(f"\nfilas: {len(textos)} · reglas: {len(reglas)} · coincidencias (regla, fila): {total} · reglas con diferencias: {malas}")
print("RESULTADO:", "OK, Filtrar Excel de la web filtra igual que el escritorio" if not malas else f"{malas} regla(s) distintas")
sys.exit(1 if malas else 0)
