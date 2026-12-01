# -*- coding: utf-8 -*-
"""equivalencia_busqueda.py — El texto de búsqueda de la base = el de Python.

Plan de MP Reader web, fase 3a. La base de búsqueda (supabase/busqueda.sql)
guarda, por cada producto, el texto en que se buscan las reglas. Tiene que ser
EXACTAMENTE el que arma `processor.texto_busqueda` con la misma fila de la copia
(mismas columnas de `datos_nube`, mismo orden, mismas minúsculas y tildes): si
difiere en un carácter, una regla podría calzar en un lado y no en el otro.

Lee las dos tablas de la copia (public.compra_agil y public.licitaciones), arma
el texto con Python y lo compara con el de la base, producto por producto.

Los productos tocados en la copia después de la última sincronización (corre
cada minuto) se cuentan aparte como «en tránsito»: no son diferencias.

Necesita SUPABASE_URL y SUPABASE_SERVICE_KEY. Sólo imprime conteos y códigos
(datos públicos de Mercado Público), nunca la clave.
"""
import os
import sys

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


def leer_copia(tabla, mapeo):
    cols = ["id", "actualizado"] + list(mapeo.values())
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
    df = pd.DataFrame(filas, columns=cols)
    return df


def leer_base(tabla):
    filas, desde = [], 0
    while True:
        r = requests.post(f"{URL}/rest/v1/rpc/bq_textos", headers=H, timeout=60,
                          json={"p_tabla": tabla, "p_desde": desde, "p_cuantos": PAGINA})
        r.raise_for_status()
        datos = r.json()
        filas.extend(datos)
        if len(datos) < PAGINA:
            break
        desde += PAGINA
    return pd.DataFrame(filas, columns=["codigo", "n", "texto", "sincronizado"])


def comparar(tabla, mapeo):
    copia = leer_copia(tabla, mapeo)
    base = leer_base(tabla)

    # Lo mismo que hace la app: encabezados de Excel, nulos a "" y todo a texto.
    inverso = {v: k for k, v in mapeo.items()}
    df = copia[list(mapeo.values())].rename(columns=inverso).fillna("")
    for c in df.columns:
        df[c] = df[c].astype(str)
    copia["texto_py"] = processor.texto_busqueda(df).to_numpy()
    copia["n"] = copia.groupby("numero_adquisicion").cumcount() + 1
    copia["actualizado"] = pd.to_datetime(copia["actualizado"], utc=True)

    base["sincronizado"] = pd.to_datetime(base["sincronizado"], utc=True)
    unido = copia.merge(base, how="outer", left_on=["numero_adquisicion", "n"],
                        right_on=["codigo", "n"], indicator=True)
    ambos = unido[unido["_merge"] == "both"]
    en_transito = unido["actualizado"] > unido["sincronizado"]

    solo_copia = unido[(unido["_merge"] == "left_only")]
    solo_base = unido[(unido["_merge"] == "right_only")]
    distintos = ambos[(ambos["texto_py"] != ambos["texto"]) & ~en_transito.loc[ambos.index]]
    transito = int(en_transito.sum())

    print(f"\n== {tabla}")
    print(f"   copia: {len(copia)} filas, {copia['numero_adquisicion'].nunique()} códigos")
    print(f"   base:  {len(base)} productos, {base['codigo'].nunique()} códigos")
    print(f"   iguales: {len(ambos) - len(distintos)} · distintos: {len(distintos)} · "
          f"sólo en la copia: {len(solo_copia)} · sólo en la base: {len(solo_base)} · "
          f"en tránsito: {transito}")
    for _, f in distintos.head(5).iterrows():
        a, b = f["texto_py"], f["texto"]
        i = next((k for k in range(min(len(a), len(b))) if a[k] != b[k]), min(len(a), len(b)))
        print(f"   ✗ {f['numero_adquisicion']} #{f['n']}: difiere en el carácter {i}: "
              f"python={a[max(i-15,0):i+15]!r} base={b[max(i-15,0):i+15]!r}")
    for _, f in solo_copia.head(3).iterrows():
        print(f"   ✗ sólo en la copia: {f['numero_adquisicion']} #{f['n']} (actualizado {f['actualizado']})")
    for _, f in solo_base.head(3).iterrows():
        print(f"   ✗ sólo en la base: {f['codigo']} #{f['n']}")

    # Lo que falta o sobra por una sincronización a medio camino (<3 min) no cuenta.
    reciente = pd.Timestamp.now(tz="UTC") - pd.Timedelta(minutes=3)
    faltan = solo_copia[solo_copia["actualizado"] < reciente]
    return len(distintos) + len(faltan) + (len(solo_base) if len(solo_base) > 20 else 0)


errores = comparar("compra_agil", datos_nube.MAPEO_COMPRA_AGIL)
errores += comparar("licitaciones", datos_nube.MAPEO_LICITACIONES)
print("\nRESULTADO:", "OK, el texto de la base es igual al de Python" if errores == 0
      else f"{errores} diferencia(s)")
sys.exit(1 if errores else 0)
