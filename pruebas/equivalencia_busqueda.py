# -*- coding: utf-8 -*-
"""equivalencia_busqueda.py — La búsqueda de la base = la de Python.

Plan de MP Reader web, fase 3a. La base de búsqueda (supabase/busqueda.sql)
guarda, por cada producto, el texto en que se buscan las reglas. Tiene que ser
EXACTAMENTE el que arma `processor.texto_busqueda` con la misma fila de la copia
(mismas columnas de `datos_nube`, mismo orden, mismas minúsculas y tildes): si
difiere en un carácter, una regla podría calzar en un lado y no en el otro.

Lee las dos tablas de la copia (public.compra_agil y public.licitaciones), arma
el texto con Python y lo compara con el de la base, producto por producto.

Después, para cada empresa, filtra con sus reglas en los dos lados
(`processor.filtrar_licitaciones` sobre la copia y `motor.filtrar_empresa` en la
base, fase 3b) y exige que encuentren exactamente las mismas filas.

Los productos tocados en la copia después de la última sincronización (corre
cada minuto) se cuentan aparte como «en tránsito»: no son diferencias.

Los registros de Actions son públicos: aquí sólo se imprimen totales. El detalle
de cada diferencia (empresa, código, regla) queda en la tabla privada
motor.bq_prueba_diferencias.

Necesita SUPABASE_URL y SUPABASE_SERVICE_KEY. Sólo imprime conteos y códigos
(datos públicos de Mercado Público), nunca la clave.
"""
import contextlib
import io
import os
import sys
from datetime import datetime, timezone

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
    errores = len(distintos) + len(faltan) + (len(solo_base) if len(solo_base) > 20 else 0)

    # Códigos que no se pueden comparar todavía: en tránsito o a medio sincronizar.
    dudosos = set(unido.loc[en_transito | (unido["_merge"] != "both"), "numero_adquisicion"].dropna())
    dudosos |= set(unido.loc[unido["_merge"] == "right_only", "codigo"].dropna())
    return errores, copia, df, dudosos


def reglas_por_empresa():
    r = requests.post(f"{URL}/rest/v1/rpc/bq_reglas_prueba", headers=H, timeout=60, json={})
    r.raise_for_status()
    por = {}
    for f in r.json():
        por.setdefault(f["empresa_id"], []).append(f["texto"])
    return por


def filtrar_en_base(empresa, tabla):
    # Supabase entrega como mucho 1.000 filas por consulta: se pide por páginas,
    # con un orden fijo para que no se repitan ni se salten filas.
    filas, desde = [], 0
    while True:
        r = requests.post(f"{URL}/rest/v1/rpc/bq_filtrar_prueba", headers=H, timeout=300,
                          params={"order": "codigo,n,regla_id", "offset": desde, "limit": PAGINA},
                          json={"p_empresa": empresa, "p_tabla": tabla})
        r.raise_for_status()
        datos = r.json()
        filas.extend(datos)
        if len(datos) < PAGINA:
            return filas
        desde += PAGINA


def coincidencias_guardadas(empresa, tabla):
    """Lo que dejó guardado el ciclo de cada minuto (fase 3c)."""
    filas, desde = [], 0
    while True:
        r = requests.post(f"{URL}/rest/v1/rpc/bq_coincidencias_prueba", headers=H, timeout=120,
                          params={"order": "codigo,n", "offset": desde, "limit": PAGINA},
                          json={"p_empresa": empresa, "p_tabla": tabla})
        r.raise_for_status()
        datos = r.json()
        filas.extend(datos)
        if len(datos) < PAGINA:
            return filas
        desde += PAGINA


def comparar_filtrado(tabla, copia, df, dudosos, reglas, corrida):
    """Mismas filas (código y número de producto) en los dos lados, por empresa."""
    total_py = total_bq = 0
    total_guardadas = [0]
    diferencias = []
    malas = 0
    for empresa, lista in reglas.items():
        # `filtrar_licitaciones` imprime conteos: no van al registro público.
        with contextlib.redirect_stdout(io.StringIO()):
            filtrado = processor.filtrar_licitaciones(df.copy(), lista)
        directas = set()
        if filtrado is not None and not filtrado.empty:
            idx = filtrado.index[filtrado["FILTRO_APLICADO"] != "Incluida por ID compartida"]
            directas = set(zip(copia.loc[idx, "numero_adquisicion"], copia.loc[idx, "n"].astype(int)))
        base = {(f["codigo"], int(f["n"])) for f in filtrar_en_base(empresa, tabla)}
        guardadas = {(f["codigo"], int(f["n"])) for f in coincidencias_guardadas(empresa, tabla)}

        py = {x for x in directas if x[0] not in dudosos}
        mala = False
        for nombre, lado in (("base", base), ("guardadas", guardadas)):
            bq = {x for x in lado if x[0] not in dudosos}
            if nombre == "base":
                total_py += len(py)
                total_bq += len(bq)
            else:
                total_guardadas[0] += len(bq)
            for c, n in sorted(py - bq)[:50]:
                diferencias.append({"tabla": tabla, "empresa": empresa, "codigo": c, "n": n,
                                    "falta_en": nombre})
            for c, n in sorted(bq - py)[:50]:
                diferencias.append({"tabla": tabla, "empresa": empresa, "codigo": c, "n": n,
                                    "sobra_en": nombre})
            mala = mala or bool(py ^ bq)
        malas += mala

    print(f"\n== filtrado de {tabla}: {len(reglas)} empresas · filas encontradas: "
          f"python {total_py}, base {total_bq}, guardadas {total_guardadas[0]} · "
          f"empresas con diferencias: {malas}")
    if diferencias:
        requests.post(f"{URL}/rest/v1/rpc/bq_prueba_anotar", headers=H, timeout=60,
                      json={"p_corrida": corrida, "p_detalles": diferencias}).raise_for_status()
        print(f"   {len(diferencias)} diferencia(s) anotadas en motor.bq_prueba_diferencias")
    return len(diferencias)


corrida = datetime.now(timezone.utc).isoformat()
reglas = reglas_por_empresa()
errores = 0
for tabla, mapeo in (("compra_agil", datos_nube.MAPEO_COMPRA_AGIL),
                     ("licitaciones", datos_nube.MAPEO_LICITACIONES)):
    e, copia, df, dudosos = comparar(tabla, mapeo)
    errores += e
    errores += comparar_filtrado(tabla, copia, df, dudosos, reglas, corrida)

print("\nRESULTADO:", "OK, la base busca y filtra igual que Python" if errores == 0
      else f"{errores} diferencia(s)")
sys.exit(1 if errores else 0)
