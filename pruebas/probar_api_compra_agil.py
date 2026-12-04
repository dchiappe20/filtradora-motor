# -*- coding: utf-8 -*-
"""Prueba de la API v2 de Compra Ágil: nombres de los campos del listado y del detalle.

Sólo imprime NOMBRES de campos y tipos, nunca el ticket.
"""
import json, os, sys, time
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo
import requests

BASE = "https://api2.mercadopublico.cl/v2/compra-agil"
TICKET = os.environ.get("MP_TICKET", "").strip()
if not TICKET: sys.exit("Falta MP_TICKET")
H = {"ticket": TICKET, "Accept": "application/json"}

def campos(x, pref=""):
    if isinstance(x, dict):
        for k, v in x.items():
            yield from campos(v, f"{pref}.{k}" if pref else k)
    elif isinstance(x, list):
        if x: yield from campos(x[0], pref + "[]")
        else: yield f"{pref}[] (vacía)"
    else:
        muestra = repr(x)[:50] if isinstance(x, (int, float, bool)) or x is None else f"str len {len(str(x))}"
        yield f"{pref}: {type(x).__name__} {muestra}"

cl = datetime.now(timezone.utc).astimezone(ZoneInfo("America/Santiago"))
desde = (cl - timedelta(minutes=30)).strftime("%Y-%m-%dT%H:%M:%S")
r = requests.get(BASE, headers=H, params={"cambio_desde": desde, "tamano_pagina": 10, "numero_pagina": 1}, timeout=60)
print("listado HTTP", r.status_code)
items = (r.json().get("payload") or {}).get("items") or []
if items:
    print("\n== campos de un item del listado"); print("\n".join(campos(items[0])))
    for intento in range(4):
        time.sleep(3 + intento * 5)
        d = requests.get(f"{BASE}/{items[0]['codigo']}", headers=H, timeout=60)
        if d.status_code != 429:
            break
    print("\ndetalle HTTP", d.status_code)
    print("\n== campos del detalle"); print("\n".join(campos(d.json().get("payload") or {})))
