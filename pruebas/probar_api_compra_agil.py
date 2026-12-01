# -*- coding: utf-8 -*-
"""Prueba de la API oficial de Compra Ágil (v2, beta): paginación y forma de los datos.

Sólo imprime estructura (nombres de campos, tipos y la paginación), nunca el ticket.
"""
import json, os, sys, time
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo
import requests

BASE = "https://api2.mercadopublico.cl/v2/compra-agil"
TICKET = os.environ.get("MP_TICKET", "").strip()
if not TICKET: sys.exit("Falta MP_TICKET")
H = {"ticket": TICKET, "Accept": "application/json"}

def forma(x, prof=0):
    if isinstance(x, dict):
        return {k: forma(v, prof + 1) for k, v in x.items()} if prof < 4 else "{...}"
    if isinstance(x, list):
        return [forma(x[0], prof + 1)] if x else []
    return type(x).__name__ + (f"={x!r}"[:60] if isinstance(x, (int, bool)) or (isinstance(x, str) and len(x) < 40) else "")

def pedir(nombre, url, params=None):
    t0 = time.time()
    r = requests.get(url, headers=H, params=params or {}, timeout=60)
    time.sleep(0.6)
    try: js = r.json()
    except Exception: js = {}
    pay = js.get("payload") if isinstance(js, dict) else None
    print(f"\n[{nombre}] HTTP {r.status_code} {time.time()-t0:.1f}s params={params}")
    print("   encabezados:", {k: v for k, v in r.headers.items() if k.lower().startswith(("x-", "retry", "ratelimit"))})
    if r.status_code != 200:
        print("   ", json.dumps(js, ensure_ascii=False)[:400])
    return js, pay

cl = datetime.now(timezone.utc).astimezone(ZoneInfo("America/Santiago"))
desde = (cl - timedelta(minutes=60)).strftime("%Y-%m-%dT%H:%M:%S")
print("Chile", cl.isoformat(), "· cambio_desde", desde)

js, pay = pedir("cambios última hora, página 1", BASE, {"cambio_desde": desde, "tamano_pagina": 50})
print("   claves raíz:", list(js.keys()) if isinstance(js, dict) else type(js))
print("   paginacion:", json.dumps((pay or {}).get("paginacion"), ensure_ascii=False))
items = (pay or {}).get("items") or []
print("   items:", len(items), "· códigos:", [i.get("codigo") for i in items[:5]])
if items:
    print("   forma de un item:", json.dumps(forma(items[0]), ensure_ascii=False, indent=1)[:3500])
    print("   fechas de 3 items:", [ (i.get("codigo"), (i.get("fechas") or {})) for i in items[:3] ])

p1 = [i.get("codigo") for i in items]
for nombre_param in ("pagina", "numero_pagina", "page", "pagina_actual"):
    _, pay2 = pedir(f"página 2 con «{nombre_param}»", BASE, {"cambio_desde": desde, "tamano_pagina": 50, nombre_param: 2})
    it2 = (pay2 or {}).get("items") or []
    cods = [i.get("codigo") for i in it2]
    print(f"   paginacion={json.dumps((pay2 or {}).get('paginacion'))} · items={len(it2)} · repetidos con p1={len(set(cods) & set(p1))}")

if items:
    cod = items[0].get("codigo")
    js3, pay3 = pedir("detalle", f"{BASE}/{cod}")
    print("   forma del detalle:", json.dumps(forma(pay3 if pay3 is not None else js3), ensure_ascii=False, indent=1)[:5000])

# ¿Ordena por cambio? ¿Viene el total del día?
_, pay4 = pedir("publicadas hoy", BASE, {"publicado_desde": cl.strftime("%Y-%m-%dT00:00:00"), "tamano_pagina": 10})
print("   paginacion hoy:", json.dumps((pay4 or {}).get("paginacion")))
