# -*- coding: utf-8 -*-
"""
resultados.py — En qué quedó lo que MP Reader vigila: quién ganó y a qué precio.

`motor.vigiladas` (ver supabase/resultados.sql) tiene lo que calzó con alguna
empresa, lo de los compradores seguidos, lo fijado y lo ofertado. Cuando una de
esas deja de estar publicada, este runner le pregunta al portal en qué quedó y lo
guarda con `public.mp_resultados_guardar`, que además deja el aviso para la
campanita.

COMPRA ÁGIL (buscador, sin ticket)
  La ficha de una cotización cerrada trae TODAS las cotizaciones recibidas, con
  proveedor, total y precio por producto, y marca la elegida
  (`proveedor_seleccionado`). Se decide en días: se pregunta hasta 20 días.

LICITACIONES (API oficial, con ticket)
  El listado por día de publicación trae el estado ACTUAL de cada licitación
  (5 publicada, 6 cerrada, 7 desierta, 8 adjudicada, 18 revocada, 19
  suspendida): una petición por día cubre todas las de ese día. Sólo a las
  adjudicadas (o con un estado que no conocemos) se les pide la ficha, que trae
  por producto el proveedor adjudicado, cantidad y precio unitario. Puede tardar
  semanas: se pregunta hasta 90 días.

Nada de esto puede romper otra cosa: si el portal falla, lo no preguntado queda
para la próxima corrida (cada código se revisa a lo más cada 3 horas).
"""
import time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed

import api_client
import auth
import compra_agil_api
from empresa_config import ticket_mercado_publico

ESTADOS_LIC = {5: "Publicada", 6: "Cerrada", 7: "Desierta", 8: "Adjudicada", 18: "Revocada", 19: "Suspendida"}
FINALES_LIC = {"Desierta", "Adjudicada", "Revocada"}
# Compra Ágil: 4 proveedor seleccionado, 5 cancelada, 6 desierta.
FINALES_CA = {4, 5, 6}

HILOS = 3                 # igual que el barrido: el portal no aguanta más
MAX_CA = 900              # fichas de Compra Ágil por corrida
MAX_DIAS_LIC = 150        # días de publicación listados por corrida
MAX_FICHAS_LIC = 600      # fichas de licitación por corrida (cuidan el ticket)
LOTE = 40


def _rpc(nombre, args):
    return auth.supabase.rpc(nombre, args).execute().data


def _guardar(filas):
    total = {"estados": 0, "resultados": 0}
    for i in range(0, len(filas), LOTE):
        try:
            r = _rpc("mp_resultados_guardar", {"p": filas[i:i + LOTE]}) or {}
            for k in total:
                total[k] += int(r.get(k) or 0)
        except Exception as e:
            print(f"[resultados] no se pudo guardar un lote: {e}", flush=True)
    return total


def _texto(x, tope=400):
    return " ".join(str(x or "").split())[:tope]


# ── Compra Ágil ──────────────────────────────────────────────────────────────
def _fila_ca(codigo):
    f = compra_agil_api._obtener_ficha(codigo)
    if not f:
        return None
    id_estado = f.get("id_estado")
    fila = {
        "tabla": "compra_agil", "codigo": codigo,
        "estado": f.get("estado"), "estado_id": id_estado,
        "final": id_estado in FINALES_CA,
        "oferentes": f.get("total_ofertas_recibidas"),
    }
    oc = f.get("ordenEmitida") or []
    rut_oc = ""
    if oc:
        fila["orden_compra"] = oc[0].get("porCode")
        fila["monto_total"] = oc[0].get("monto_total")
        # El portal la rotula «Buyer», pero es el proveedor al que se le emitió la OC.
        rut_oc = "".join(ch for ch in str(oc[0].get("porBuyerOrganizationTaxID") or "") if ch.isalnum()).upper()
    provs = f.get("proveedores_cotizando") or []
    if provs:
        ofertas = []
        for p in provs:
            rut = str(p.get("rut_proveedor") or "")
            limpio = "".join(ch for ch in rut if ch.isalnum()).upper()
            ganador = p.get("proveedor_seleccionado") == 1 or (bool(rut_oc) and limpio == rut_oc)
            ofertas.append({
                "rut": rut, "proveedor": p.get("razon_social"), "ganador": ganador,
                "monto_total": p.get("monto_total"),
                "detalle": [{"descripcion": _texto(x.get("descripcion")), "cantidad": x.get("cantidad"),
                             "precio_unitario": x.get("precio_unitario")}
                            for x in (p.get("productos_cotizados") or [])],
            })
        fila["ofertas"] = ofertas
    return fila


def compra_agil():
    pend = _rpc("mp_resultados_pendientes", {"p_tabla": "compra_agil", "p_limite": MAX_CA}) or []
    print(f"[compra ágil] {len(pend)} por preguntar", flush=True)
    filas, fallidas = [], 0
    with ThreadPoolExecutor(max_workers=HILOS) as ex:
        futuros = {ex.submit(_fila_ca, p["codigo"]): p["codigo"] for p in pend}
        for fut in as_completed(futuros):
            try:
                fila = fut.result()
            except Exception:
                fila = None
            if fila:
                filas.append(fila)
            else:
                fallidas += 1
    r = _guardar(filas)
    print(f"[compra ágil] revisadas {len(filas)}, sin respuesta {fallidas}; "
          f"estados nuevos {r['estados']}, resultados nuevos {r['resultados']}", flush=True)


# ── Licitaciones ─────────────────────────────────────────────────────────────
def _ficha_lic(codigo):
    for intento in range(4):
        try:
            resp = api_client._api_get({"codigo": codigo, "ticket": ticket_mercado_publico()}, 30)
        except Exception:
            time.sleep(2 * (intento + 1))
            continue
        if resp.status_code == 200:
            return (resp.json().get("Listado") or [None])[0]
        if resp.status_code in (429, 500, 502, 503, 504):
            time.sleep(api_client._espera_429(resp, 2 * (intento + 1)))
            continue
        return None
    return None


def _fila_lic(codigo):
    l = _ficha_lic(codigo)
    if not l:
        return None
    estado = l.get("Estado")
    ce = l.get("CodigoEstado")
    adj = l.get("Adjudicacion") or {}
    fila = {
        "tabla": "licitaciones", "codigo": codigo,
        "estado": estado or ESTADOS_LIC.get(ce), "estado_id": ce,
        "final": (estado in FINALES_LIC) or ce in (7, 8, 18),
        "oferentes": adj.get("NumeroOferentes"),
        "url_acta": adj.get("UrlActa"),
    }
    por_rut = {}
    for it in ((l.get("Items") or {}).get("Listado") or []):
        a = it.get("Adjudicacion") or {}
        rut = a.get("RutProveedor")
        if not rut:
            continue
        o = por_rut.setdefault(rut, {"rut": rut, "proveedor": a.get("NombreProveedor"), "ganador": True,
                                     "monto_total": 0.0, "detalle": []})
        cant, precio = a.get("Cantidad") or 0, a.get("MontoUnitario") or 0
        o["monto_total"] += float(cant) * float(precio)
        o["detalle"].append({"descripcion": _texto(it.get("Descripcion") or it.get("NombreProducto")),
                             "cantidad": cant, "precio_unitario": precio})
    if por_rut:
        fila["ofertas"] = list(por_rut.values())
        fila["monto_total"] = sum(o["monto_total"] for o in por_rut.values())
    return fila


def licitaciones():
    pend = _rpc("mp_resultados_pendientes", {"p_tabla": "licitaciones", "p_limite": 4000}) or []
    print(f"[licitaciones] {len(pend)} por preguntar", flush=True)
    por_dia, a_ficha, filas = defaultdict(list), [], []
    for p in pend:
        d = str(p.get("publicada") or "")[:10]
        if len(d) == 10 and d[4] == "-" and d[7] == "-":
            por_dia[f"{d[8:10]}{d[5:7]}{d[0:4]}"].append(p)
        else:
            a_ficha.append(p["codigo"])

    dias = sorted(por_dia, key=lambda s: (s[4:], s[2:4], s[:2]), reverse=True)[:MAX_DIAS_LIC]
    for dia in dias:
        listado, ok = api_client._listar_dia(dia)
        if not ok:
            continue
        estados = {x.get("CodigoExterno"): x.get("CodigoEstado") for x in listado}
        for p in por_dia[dia]:
            ce = estados.get(p["codigo"])
            nombre = ESTADOS_LIC.get(ce)
            if ce is None or ce == 8 or nombre is None:
                a_ficha.append(p["codigo"])      # adjudicada, o algo que hay que mirar de cerca
            else:
                filas.append({"tabla": "licitaciones", "codigo": p["codigo"], "estado": nombre,
                              "estado_id": ce, "final": nombre in FINALES_LIC})

    a_ficha = a_ficha[:MAX_FICHAS_LIC]
    with ThreadPoolExecutor(max_workers=HILOS) as ex:
        for fut in as_completed([ex.submit(_fila_lic, c) for c in a_ficha]):
            try:
                fila = fut.result()
            except Exception:
                fila = None
            if fila:
                filas.append(fila)
    r = _guardar(filas)
    api_client.registrar_consumo("resultados")
    print(f"[licitaciones] días listados {len(dias)}, fichas {len(a_ficha)}, guardadas {len(filas)}; "
          f"estados nuevos {r['estados']}, resultados nuevos {r['resultados']}", flush=True)


if __name__ == "__main__":
    for paso in (compra_agil, licitaciones):
        try:
            paso()
        except Exception as e:
            print(f"[resultados] {paso.__name__} falló: {type(e).__name__}: {e}", flush=True)
