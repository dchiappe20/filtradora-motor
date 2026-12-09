# -*- coding: utf-8 -*-
"""sonda_resultados.py — Mira, sin guardar nada, qué devuelve el portal cuando
una licitación ya se adjudicó y cuando una Compra Ágil ya tiene proveedor
seleccionado. Sirve para diseñar «Quién ganó» (MP Reader) con datos reales.

Sólo imprime la FORMA de las respuestas y unos pocos valores públicos. Nunca el
ticket: va en los parámetros y no se imprime ninguna URL.
"""
import json
from datetime import date, timedelta

import requests

import api_client
import compra_agil_api
from empresa_config import ticket_mercado_publico


def recorte(x, n=1800):
    t = json.dumps(x, ensure_ascii=False, default=str)
    return t if len(t) <= n else t[:n] + "…"


def licitaciones():
    print("=== LICITACIONES ===", flush=True)
    for dias in range(2, 12):
        f = (date.today() - timedelta(days=dias)).strftime("%d%m%Y")
        r = api_client._api_get({"estado": "adjudicada", "fecha": f, "ticket": ticket_mercado_publico()}, 30)
        print(f"listado adjudicadas {f}: HTTP {r.status_code}", flush=True)
        if r.status_code != 200:
            continue
        lst = r.json().get("Listado") or []
        print(f"  {len(lst)} en el listado; primera: {recorte(lst[:1], 600)}", flush=True)
        for it in lst[:2]:
            cod = it.get("CodigoExterno")
            d = api_client._api_get({"codigo": cod, "ticket": ticket_mercado_publico()}, 30)
            print(f"  ficha {cod}: HTTP {d.status_code}", flush=True)
            if d.status_code != 200:
                continue
            l = (d.json().get("Listado") or [{}])[0]
            print("   Estado:", l.get("Estado"), l.get("CodigoEstado"), "| Fechas:", recorte(l.get("Fechas"), 500))
            print("   Adjudicacion:", recorte(l.get("Adjudicacion"), 800))
            items = (l.get("Items") or {}).get("Listado") or []
            for i in items[:3]:
                print("   item", i.get("Correlativo"), recorte({k: i.get(k) for k in ("Descripcion", "Cantidad", "Adjudicacion")}, 700))
        if lst:
            break
    # El listado por fecha de publicación trae el estado actual de cada una
    f = (date.today() - timedelta(days=20)).strftime("%d%m%Y")
    r = api_client._api_get({"fecha": f, "ticket": ticket_mercado_publico()}, 30)
    if r.status_code == 200:
        lst = r.json().get("Listado") or []
        cuenta = {}
        for it in lst:
            k = f"{it.get('CodigoEstado')}:{it.get('Estado', '')}"
            cuenta[k] = cuenta.get(k, 0) + 1
        print(f"listado del {f} (publicación): {len(lst)}; estados: {cuenta}; claves: {list((lst or [{}])[0].keys())}", flush=True)
    api_client.registrar_consumo("sonda_resultados")


def compra_agil():
    print("=== COMPRA ÁGIL ===", flush=True)
    import time
    d0 = (date.today() - timedelta(days=3)).isoformat()
    r = None
    for intento in range(6):
        params = {"page_number": 1 + intento, "page_size": 12, "order_by": "recent", "date_from": d0, "date_to": d0}
        r = requests.get(compra_agil_api.API_URL, params=params, headers=compra_agil_api._HEADERS, timeout=60)
        print("listado sin filtro de estado, página", 1 + intento, ":", r.status_code, flush=True)
        if r.status_code == 200:
            break
        time.sleep(5)
    if r is None or r.status_code != 200:
        return
    pl = r.json().get("payload") or {}
    res = pl.get("resultados") or pl.get("items") or pl.get("data") or []
    if isinstance(pl, dict) and not res:
        print("  claves del payload:", list(pl.keys()))
    cuenta = {}
    for it in res:
        e = str(it.get("estado"))
        cuenta[e] = cuenta.get(e, 0) + 1
    print("  estados:", cuenta, "| claves:", list((res or [{}])[0].keys()), flush=True)
    vistos = 0
    for objetivo in ("proveedor seleccionado", "desierta", "cancelada", "cerrada"):
        for it in res:
            if str(it.get("estado", "")).lower() == objetivo:
                f = compra_agil_api._obtener_ficha(it.get("codigo"))
                if not f:
                    continue
                print(f"  ficha {it.get('codigo')} ({objetivo}):")
                print("   claves:", list(f.keys()))
                for k in ("estado", "id_estado", "motivo_seleccion", "criterio_seleccion", "total_ofertas_recibidas",
                          "motivo_desierta", "ordenEmitida", "ordenCompraOculta", "presupuesto_estimado", "moneda"):
                    print(f"   {k}:", recorte(f.get(k), 300))
                print("   proveedores_cotizando:", recorte(f.get("proveedores_cotizando"), 1500), flush=True)
                vistos += 1
                break
    print("fichas vistas:", vistos)


if __name__ == "__main__":
    try:
        compra_agil()
    except Exception as e:
        print("compra ágil falló:", type(e).__name__, e)
