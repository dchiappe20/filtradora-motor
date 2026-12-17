// compra-agil-api — PRUEBA EN PARALELO de la API oficial de Compra Ágil (v2) y,
// desde el 04-12-2026, RESPALDO del portal: lo que la copia no tiene a los 20
// minutos se pide aquí y se escribe en la copia (supabase/api_respaldo_completo.sql).
//
// Plan de MP Reader web, punto 2.1. Cada 5 minutos pregunta a la API qué
// cotizaciones cambiaron desde la última vez y lo guarda en tablas de prueba
// (supabase/prueba_api_compra_agil.sql). NO escribe en la copia compartida
// (public.compra_agil) ni en nada que vean los clientes: sirve para comparar,
// durante 1 o 2 semanas, contra lo que trae el buscador del portal.
//
// CÓMO HABLA CON LA API (probado el 24-11 y el 01-12-2026)
//
//   · GET https://api2.mercadopublico.cl/v2/compra-agil, con el ticket en el
//     encabezado `ticket` (no en la dirección: así no queda en ningún registro).
//   · `cambio_desde` en HORA DE CHILE SIN ZONA (2026-12-01T15:30:00). Con «Z» o
//     con desfase devuelve 0 o resultados corridos.
//   · Paginación: `numero_pagina` y `tamano_pagina` (10 a 50). Cualquier otro
//     parámetro responde 400 PARAMETROS_DESCONOCIDOS.
//   · Las fechas vienen en hora de Chile aunque digan «Z». La base las guarda
//     como hora de Chile.
//   · El listado viene de lo más reciente a lo más antiguo. Si algo cambia
//     mientras se pagina, sube a la página 1: se ve en la pasada siguiente,
//     porque su cambio es posterior al cursor.
//   · Sólo las nuevas necesitan el detalle (/v2/compra-agil/{codigo}), que trae
//     los productos. Tarda de 2 a 9 segundos.
//
// CUPO DEL TICKET
//
// El ticket es uno para todo (unas 4 consultas por segundo y 10.000 al día,
// sumando Licitaciones). Aquí va de a una consulta para el listado y de a 2
// para los detalles, se respeta `Retry-After` ante un 429 y cada consulta se
// suma al contador (origen «compra-agil-prueba»).

declare const EdgeRuntime: { waitUntil(promesa: Promise<unknown>): void } | undefined;

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
// El ticket: secreto de la función o, si no está, el Vault de la base (mp_ticket).
let TICKET = Deno.env.get("MP_TICKET") ?? "";
const URL_API = "https://api2.mercadopublico.cl/v2/compra-agil";
const ORIGEN = "compra-agil-prueba";

// La clave de servicio: la antigua (JWT) si está; si no, la primera de las
// nuevas (`sb_secret_...`), que sólo va en `apikey`.
function claveServicio(): string {
  const antigua = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (antigua) return antigua;
  try {
    const nuevas = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}") as Record<string, string>;
    return Object.values(nuevas)[0] ?? "";
  } catch (_) {
    return "";
  }
}
const CLAVE = claveServicio();

export const TAMANO_PAGINA = 50;
const MAX_PAGINAS = 30;              // 1.500 cambios: una hora punta entera
const SOLAPE_MIN = 2;                // se repregunta un poco antes del cursor
const HILOS_DETALLE = 1;             // con 2 chocaba con Licitaciones: ~570 respuestas 429 al día
const TIMEOUT_MS = 30_000;
const LIMITE_LISTADO_MS = 70_000;    // más que esto listando y no queda para detalles
const PRESUPUESTO_MS = 115_000;      // 150 s de pared en el plan gratis: margen para guardar
const MAX_DETALLES = 80;

type Dict = { [clave: string]: unknown };

type Cuenta = {
  consultas: number;
  esperarMs: number;
  errores: { [codigo: string]: number };
  msListado: number[];
  msDetalle: number[];
};

async function rpc<T>(nombre: string, cuerpo: unknown): Promise<T> {
  const headers: Record<string, string> = { apikey: CLAVE, "Content-Type": "application/json" };
  if (!CLAVE.startsWith("sb_")) headers.Authorization = `Bearer ${CLAVE}`;
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${nombre}`, {
    method: "POST",
    headers,
    body: JSON.stringify(cuerpo),
  });
  if (!r.ok) throw new Error(`rpc ${nombre}: HTTP ${r.status} ${(await r.text()).slice(0, 300)}`);
  return (await r.json()) as T;
}

/** Que un error nunca deje el ticket a la vista en el registro. */
function sinTicket(texto: string): string {
  return TICKET ? texto.split(TICKET).join("***") : texto;
}

/** «2026-12-01 15:30» de la base → «2026-12-01T15:28:00» para `cambio_desde`
 *  (con el solape ya restado). La base entrega el cursor en hora de Chile. */
export function cambioDesde(cursor: string, solapeMin = SOLAPE_MIN): string {
  const limpio = cursor.replace(" ", "T").replace(/Z$/, "").slice(0, 19);
  // Se opera como si fuera UTC para no mezclar el huso del servidor: sólo se
  // restan minutos y se vuelve a escribir igual.
  const ms = Date.parse(limpio + "Z");
  if (!Number.isFinite(ms)) throw new Error(`cursor inválido: ${cursor}`);
  return new Date(ms - solapeMin * 60_000).toISOString().slice(0, 19);
}

/** El `fecha_ultimo_cambio` más nuevo de una lista, como texto sin zona. */
export function ultimoCambio(items: Dict[]): string | null {
  let mayor: string | null = null;
  for (const it of items) {
    const f = ((it.fechas ?? {}) as Dict).fecha_ultimo_cambio;
    if (typeof f !== "string" || !f) continue;
    const t = f.replace(" ", "T").replace(/Z$/, "").slice(0, 19);
    if (mayor === null || t > mayor) mayor = t;
  }
  return mayor;
}

function anotarError(cuenta: Cuenta, estado: number | "timeout") {
  const clave = estado === 429 || estado === 504 ? String(estado) : "otros";
  cuenta.errores[clave] = (cuenta.errores[clave] ?? 0) + 1;
}

/** Una consulta a la API, con un reintento ante 429/5xx o tiempo agotado. */
async function pedir(url: URL, cuenta: Cuenta, tiempos: number[]): Promise<Dict | null> {
  for (let intento = 0; intento < 2; intento++) {
    if (cuenta.esperarMs > 0) {
      await new Promise((listo) => setTimeout(listo, cuenta.esperarMs));
      cuenta.esperarMs = 0;
    }
    const t0 = Date.now();
    cuenta.consultas++;
    try {
      const r = await fetch(url, {
        headers: { ticket: TICKET, Accept: "application/json" },
        signal: AbortSignal.timeout(TIMEOUT_MS),
      });
      tiempos.push(Date.now() - t0);
      if (r.status === 200) {
        const j = (await r.json()) as { success?: string; payload?: Dict };
        return j.success === "OK" && j.payload ? j.payload : null;
      }
      anotarError(cuenta, r.status);
      if (r.status === 429) {
        const pedida = Number(r.headers.get("Retry-After") ?? "0");
        cuenta.esperarMs = Number.isFinite(pedida) && pedida > 0 ? Math.min(pedida * 1000, 20_000) : 3000;
        continue;
      }
      if ([500, 502, 503, 504].includes(r.status)) {
        cuenta.esperarMs = 2000;
        continue;
      }
      return null;
    } catch (_) {
      tiempos.push(Date.now() - t0);
      anotarError(cuenta, "timeout");
      cuenta.esperarMs = 2000;
    }
  }
  return null;
}

function promedio(xs: number[]): number | null {
  return xs.length ? Math.round(xs.reduce((a, b) => a + b, 0) / xs.length) : null;
}

async function repasar(cuenta: Cuenta): Promise<Dict> {
  const t0 = Date.now();
  const cursor = await rpc<string>("ca_api_cursor", {});
  const desde = cambioDesde(cursor);

  // 1) Todas las páginas de cambios desde el cursor.
  let paginas = 0;
  let totalPaginas = 0;
  let totalResultados = 0;
  let nuevas = 0;
  let cambiadas = 0;
  let items = 0;
  let cortada = false;        // falló una página o se acabó el tiempo
  let topeDePaginas = false;  // más cambios que MAX_PAGINAS (p. ej. tras una caída)
  let mayor: string | null = null;
  let ordenDesc = true;
  for (let p = 1; p <= MAX_PAGINAS; p++) {
    if (Date.now() - t0 > LIMITE_LISTADO_MS) {
      cortada = true;
      break;
    }
    const url = new URL(URL_API);
    url.searchParams.set("cambio_desde", desde);
    url.searchParams.set("tamano_pagina", String(TAMANO_PAGINA));
    url.searchParams.set("numero_pagina", String(p));
    const pay = await pedir(url, cuenta, cuenta.msListado);
    if (!pay) {
      cortada = true;
      break;
    }
    paginas++;
    const lista = (pay.items ?? []) as Dict[];
    const pag = (pay.paginacion ?? {}) as Dict;
    totalPaginas = Number(pag.total_paginas ?? 0);
    totalResultados = Number(pag.total_resultados ?? 0);
    if (lista.length === 0) break;

    // ¿Viene de lo más nuevo a lo más viejo? (se anota para la prueba)
    const fechas = lista
      .map((it) => String(((it.fechas ?? {}) as Dict).fecha_ultimo_cambio ?? ""))
      .filter((f) => f);
    for (let i = 1; i < fechas.length; i++) if (fechas[i] > fechas[i - 1]) ordenDesc = false;

    const m = ultimoCambio(lista);
    if (m && (mayor === null || m > mayor)) mayor = m;
    items += lista.length;
    const r = await rpc<{ nuevas: number; cambiadas: number }>("ca_api_guardar_lista", { p_items: lista });
    nuevas += r.nuevas;
    cambiadas += r.cambiadas;
    if (p >= totalPaginas || lista.length < TAMANO_PAGINA) break;
    if (p === MAX_PAGINAS) topeDePaginas = true;
  }

  // 2) Detalles (productos) de las que aún no lo tienen, de a 2 a la vez.
  const sinDetalle = await rpc<string[]>("ca_api_sin_detalle", { p_limite: MAX_DETALLES });
  const detalles: Dict[] = [];
  let siguiente = 0;
  const trabajador = async () => {
    while (siguiente < sinDetalle.length && Date.now() - t0 < PRESUPUESTO_MS) {
      const codigo = sinDetalle[siguiente++];
      const pay = await pedir(new URL(`${URL_API}/${encodeURIComponent(codigo)}`), cuenta, cuenta.msDetalle);
      if (pay) detalles.push({ codigo, nombre: pay.nombre ?? null, productos: pay.productos_solicitados ?? [] });
      else detalles.push({ codigo, fallo: true });
    }
  };
  await Promise.all(Array.from({ length: HILOS_DETALLE }, trabajador));

  // 3) Si la lista quedó a medias por un fallo o por tiempo, el cursor no avanza:
  //    lo no leído es más viejo que lo leído y la pasada siguiente lo vuelve a
  //    pedir. Si fue por el tope de páginas (habría que leer demasiado), se
  //    avanza igual y se anota cuántas quedaron sin ver: si no, nunca saldría.
  const resumen: Dict = {
    hora: new Date().toISOString(),
    cambio_desde: desde,
    paginas,
    total_paginas: totalPaginas,
    total_resultados: totalResultados,
    items,
    nuevas,
    cambiadas,
    detalles: detalles.filter((d) => !d.fallo).length,
    detalles_fallidos: detalles.filter((d) => d.fallo).length,
    consultas: cuenta.consultas,
    errores: cuenta.errores,
    cortada,
    tope_de_paginas: topeDePaginas,
    sin_ver: topeDePaginas ? Math.max(totalResultados - items, 0) : 0,
    orden_desc: ordenDesc,
    ms_listado_promedio: promedio(cuenta.msListado),
    ms_detalle_promedio: promedio(cuenta.msDetalle),
    ms: Date.now() - t0,
  };
  await rpc<number>("ca_api_cerrar_corrida", {
    p_detalles: detalles,
    p_cursor: cortada ? null : mayor,
    p_corrida: resumen,
  });
  return resumen;
}

async function registrarConsumo(consultas: number): Promise<void> {
  if (consultas <= 0) return;
  try {
    await rpc<number>("ticket_sumar_consumo", { p_origen: ORIGEN, p_consultas: consultas });
  } catch (e) {
    console.error("[consumo] no se pudo registrar:", sinTicket(String(e)));
  }
}

async function repasarYAnotar(): Promise<void> {
  const cuenta: Cuenta = { consultas: 0, esperarMs: 0, errores: {}, msListado: [], msDetalle: [] };
  try {
    console.log(JSON.stringify(await repasar(cuenta)));
  } catch (e) {
    const error = sinTicket(String(e));
    console.error("pasada fallida:", error);
    try {
      await rpc<number>("ca_api_cerrar_corrida", {
        p_detalles: [], p_cursor: null,
        p_corrida: { hora: new Date().toISOString(), consultas: cuenta.consultas, errores: cuenta.errores, fallo: error },
      });
    } catch (_) {
      // sin base no hay dónde anotarlo
    }
  } finally {
    await registrarConsumo(cuenta.consultas);
  }
}

Deno.serve(async (req) => {
  // Sólo la llama pg_cron, con la clave del Vault que usa compra-agil-reciente:
  // sin esto cualquiera podría gastar el ticket, que es personal.
  const secreto = req.headers.get("x-cron-secreto") ?? "";
  let autorizado = false;
  try {
    autorizado = secreto.length > 0 &&
      (await rpc<boolean>("compra_agil_reciente_autorizado", { p_secreto: secreto }));
  } catch (e) {
    console.error("no se pudo comprobar la clave:", sinTicket(String(e)));
  }
  if (!autorizado) return new Response("no autorizado", { status: 401 });
  if (!TICKET) {
    try {
      TICKET = (await rpc<string | null>("mp_ticket", {})) ?? "";
    } catch (_) {
      // sin Vault: se queda vacío y contesta 500 abajo
    }
  }
  if (!TICKET) return new Response("falta MP_TICKET en los secretos de la función", { status: 500 });

  const trabajo = repasarYAnotar();
  if (typeof EdgeRuntime !== "undefined" && EdgeRuntime) {
    EdgeRuntime.waitUntil(trabajo);
    return Response.json({ aceptado: true }, { status: 202 });
  }
  await trabajo;
  return Response.json({ aceptado: true });
});
