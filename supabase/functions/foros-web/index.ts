// foros-web — Foros inversos para MP Reader web: revisar a mano y ver mensajes.
//
// POR QUÉ EXISTE
//
// El escritorio lee el foro de cada licitación directo del portal
// (foro_inverso.py): ficha pública -> página del foro -> JSON de aclaraciones.
// Un navegador no puede hacerlo desde mp.rendapps.cl, así que lo hace esta
// función, con los mismos pasos y los mismos textos que el barrido nocturno
// (revisar_foros_nocturno.py), para que la pantalla diga lo mismo venga de
// donde venga la revisión.
//
// QUÉ HACE
//
//   · POST {accion: "revisar", codigos: [hasta 5]}: revisa esas licitaciones de
//     la lista de la empresa y guarda lo que vio (public.foros_aplicar_revision).
//     Antes la web contó la revisión del día (core.mp_foros_iniciar_revision);
//     core.mp_foros_contexto lo exige y dice empresa, nombres y qué códigos son suyos.
//   · POST {accion: "mensajes", codigo}: el foro completo, en vivo, sin guardar.
//   · Exige sesión de MP Reader (se pregunta a la base con el token de la
//     persona); verify_jwt = false sólo para contestar el OPTIONS de CORS.
//   · No usa el ticket de Mercado Público.

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const DETALLE_FICHA_URL = "https://www.mercadopublico.cl/Procurement/Modules/RFB/DetailsAcquisition.aspx";
const SERVICES_JS_URL = "https://www.mercadopublico.cl/Foros/servicesJS.aspx";
const MAX_CODIGOS = 5;
const PAUSA_MS = 3000; // config.FORO_INVERSO_PAUSA_SEGUNDOS
const TIMEOUT_MS = 25_000;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (cuerpo: unknown, status = 200) =>
  new Response(JSON.stringify(cuerpo), { status, headers: { ...CORS, "Content-Type": "application/json" } });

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

/** Llama una función de la base como la persona (su token) o como servicio. */
async function rpc<T>(nombre: string, cuerpo: unknown, opciones: { req?: Request; esquema?: string }): Promise<T> {
  const headers: Record<string, string> = { "Content-Type": "application/json" };
  if (opciones.req) {
    headers.apikey = opciones.req.headers.get("apikey") ?? "";
    headers.Authorization = opciones.req.headers.get("Authorization") ?? "";
  } else {
    const clave = claveServicio();
    headers.apikey = clave;
    if (!clave.startsWith("sb_")) headers.Authorization = `Bearer ${clave}`;
  }
  if (opciones.esquema) headers["Content-Profile"] = opciones.esquema;
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${nombre}`, { method: "POST", headers, body: JSON.stringify(cuerpo) });
  const texto = await r.text();
  if (!r.ok) {
    let mensaje = "";
    try { mensaje = (JSON.parse(texto) as { message?: string }).message ?? ""; } catch (_) { /* no es JSON */ }
    throw Object.assign(new Error(mensaje || `HTTP ${r.status}`), { status: r.status });
  }
  return JSON.parse(texto) as T;
}

// ── Portal: una «sesión» con sus cookies, como requests.Session ──────────────

class Sesion {
  private cookies = new Map<string, string>();

  private guardar(r: Response) {
    for (const [k, v] of r.headers) {
      if (k.toLowerCase() !== "set-cookie") continue;
      const par = v.split(";")[0];
      const i = par.indexOf("=");
      if (i > 0) this.cookies.set(par.slice(0, i).trim(), par.slice(i + 1).trim());
    }
  }

  private cabeceras(extra: Record<string, string> = {}) {
    const h: Record<string, string> = {
      "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36",
      "Accept-Language": "es-CL,es;q=0.9,en;q=0.8",
      ...extra,
    };
    if (this.cookies.size) h.Cookie = [...this.cookies].map(([k, v]) => `${k}=${v}`).join("; ");
    return h;
  }

  /** GET siguiendo redirecciones a mano para no perder cookies. -> {url, texto} */
  async get(url: string, extra: Record<string, string> = {}): Promise<{ url: string; texto: string }> {
    let actual = url;
    for (let saltos = 0; saltos < 8; saltos++) {
      const r = await fetch(actual, { headers: this.cabeceras(extra), redirect: "manual", signal: AbortSignal.timeout(TIMEOUT_MS) });
      this.guardar(r);
      if (r.status >= 300 && r.status < 400 && r.headers.get("location")) {
        await r.body?.cancel();
        actual = new URL(r.headers.get("location")!, actual).toString();
        continue;
      }
      if (!r.ok) throw new Error(`El portal respondió ${r.status}`);
      return { url: actual, texto: await r.text() };
    }
    throw new Error("Demasiadas redirecciones del portal");
  }

  async post(url: string, datos: Record<string, string>, extra: Record<string, string>): Promise<string> {
    const r = await fetch(url, {
      method: "POST",
      headers: this.cabeceras({ ...extra, "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8" }),
      body: new URLSearchParams(datos).toString(),
      signal: AbortSignal.timeout(TIMEOUT_MS),
    });
    this.guardar(r);
    if (!r.ok) throw new Error(`El portal respondió ${r.status}`);
    return await r.text();
  }
}

const ENTIDADES: Record<string, string> = {
  amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " ", aacute: "á", eacute: "é", iacute: "í", oacute: "ó",
  uacute: "ú", Aacute: "Á", Eacute: "É", Iacute: "Í", Oacute: "Ó", Uacute: "Ú", ntilde: "ñ", Ntilde: "Ñ", uuml: "ü",
  Uuml: "Ü", ordm: "º", ordf: "ª", deg: "°",
};
const desescapar = (t: string) => t.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e: string) =>
  e[0] === "#" ? String.fromCodePoint(e[1].toLowerCase() === "x" ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10)) : ENTIDADES[e] ?? m);

const normalizar = (t: unknown) => String(t ?? "").normalize("NFKD").replace(/[̀-ͯ]/g, "").toLowerCase().trim();
const estaCerrada = (estado: string) => normalizar(estado).includes("cerrad");
const esIrreversible = (estado: string) => ["adjudicad", "desiert", "revocad", "cancelad"].some((k) => normalizar(estado).includes(k));

type Ficha = { codigo: string; nombre: string; estado: string; cliente: string; url_ficha: string; foro_url: string };

async function datosFicha(s: Sesion, codigo: string): Promise<Ficha> {
  const { url, texto } = await s.get(`${DETALLE_FICHA_URL}?idLicitacion=${encodeURIComponent(codigo)}`);
  const campo = (rx: RegExp) => { const m = rx.exec(texto); return m ? desescapar(m[1]).trim() : ""; };
  const foro = /id="imgAclaracionOferta"[^>]*href="([^"]+)"/.exec(texto);
  return {
    codigo,
    nombre: campo(/id="lblFicha1Nombre"[^>]*>([^<]*)</),
    estado: campo(/id="lblFicha1Estado"[^>]*>([^<]*)</),
    cliente: campo(/id="lnkFicha2Razon"[^>]*>([^<]+)</),
    url_ficha: url,
    foro_url: foro ? new URL(desescapar(foro[1]), DETALLE_FICHA_URL).toString() : "",
  };
}

type Aclaracion = {
  idP?: unknown; Nombre?: string; FechaPregunta?: string; Proveedor?: string; ProvResp?: string; ATiempoResponder?: unknown;
  Respuesta?: { Proveedor?: string; Descripcion?: string; FechaRespuesta?: string; Fecha?: string }[];
};

/** -> {aclaraciones, tieneForo} */
async function aclaracionesDe(s: Sesion, f: Ficha): Promise<{ aclaraciones: Aclaracion[]; tieneForo: boolean }> {
  if (!f.foro_url) return { aclaraciones: [], tieneForo: false };
  const foro = await s.get(f.foro_url, { Referer: f.url_ficha || DETALLE_FICHA_URL });
  const m = /intRBFCode\s*=\s*"(\d+)"/.exec(foro.texto);
  if (!m) return { aclaraciones: [], tieneForo: false };
  const texto = await s.post(SERVICES_JS_URL, { opt: "3", RFBCode: m[1] }, {
    Referer: foro.url, "X-Requested-With": "XMLHttpRequest", Accept: "application/json, text/javascript, */*; q=0.01",
  });
  try {
    const datos = JSON.parse(texto);
    return { aclaraciones: Array.isArray(datos) ? datos : [], tieneForo: true };
  } catch (_) {
    return { aclaraciones: [], tieneForo: true };
  }
}

/** Las aclaraciones donde aparece la empresa (foro_inverso._analizar_aclaraciones). */
function analizar(aclaraciones: Aclaracion[], variantes: string[]) {
  const menciona = (t: unknown) => { const n = normalizar(t); return variantes.some((v) => n.includes(v)); };
  const hallazgos: { idp: string; pregunta: string; fecha_pregunta: string; pendiente: boolean }[] = [];
  for (const a of aclaraciones) {
    const respuestas = a.Respuesta ?? [];
    const involucra = menciona(a.Proveedor) || respuestas.some((r) => menciona(r.Proveedor)) || menciona(a.ProvResp);
    if (!involucra) continue;
    const yaRespondio = respuestas.some((r) => menciona(r.Proveedor) && String(r.Descripcion ?? "").trim());
    hallazgos.push({
      idp: a.idP == null ? "" : String(a.idP),
      pregunta: String(a.Nombre ?? "").trim(),
      fecha_pregunta: String(a.FechaPregunta ?? ""),
      pendiente: !!a.ATiempoResponder && !yaRespondio,
    });
  }
  return hallazgos;
}

/** La frase de la tabla, idéntica a foro_inverso.resumen_de_revision. */
function resumen(estado: string, revision: { error?: boolean; tieneForo: boolean; hallazgos: { pendiente: boolean }[] } | null, empresa: string) {
  if (!revision) {
    if (esIrreversible(estado)) return { estado_foro: "Proceso terminado", menciones: 0, pendientes: 0 };
    return { estado_foro: "Aún no cierra: sin foro que revisar", menciones: 0, pendientes: 0 };
  }
  if (revision.error) return { estado_foro: "No se pudo revisar", menciones: 0, pendientes: 0 };
  if (!revision.tieneForo) return { estado_foro: "Sin foro de aclaraciones", menciones: 0, pendientes: 0 };
  const h = revision.hallazgos;
  if (!h.length) return { estado_foro: `Sin menciones a ${empresa}`, menciones: 0, pendientes: 0 };
  const p = h.filter((x) => x.pendiente).length;
  const texto = p ? (p === 1 ? "1 mención sin responder" : `${p} menciones sin responder`)
    : (h.length === 1 ? "1 mención respondida" : `${h.length} menciones respondidas`);
  return { estado_foro: texto, menciones: h.length, pendientes: p };
}

const dormir = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function revisar(req: Request, codigosPedidos: string[]) {
  const ctx = await rpc<{ empresa_id: string; nombres: string[]; codigos: string[] }>(
    "mp_foros_contexto", { p_codigos: codigosPedidos }, { req, esquema: "core" });
  const nombres = (ctx.nombres ?? []).map((n) => String(n).trim()).filter(Boolean);
  const variantes = [...new Set(nombres.map(normalizar).filter(Boolean))];
  if (!variantes.length) return json({ error: "Elija con qué nombre buscar a su empresa en los foros." }, 400);

  const s = new Sesion();
  const filas: Record<string, unknown>[] = [];
  const resultados: { codigo: string; estado_foro: string; error?: string }[] = [];
  for (const [i, codigo] of ctx.codigos.entries()) {
    if (i > 0) await dormir(PAUSA_MS);
    let f: Ficha;
    try {
      f = await datosFicha(s, codigo);
    } catch (e) {
      // Igual que el nocturno: se conserva y se reintenta otro día.
      resultados.push({ codigo, estado_foro: "No se pudo leer la ficha", error: String((e as Error).message ?? e) });
      continue;
    }
    if (esIrreversible(f.estado)) {
      filas.push({ codigo, egresar: true });
      resultados.push({ codigo, estado_foro: `Proceso terminado (${f.estado}): sale de la lista` });
      continue;
    }
    if (!estaCerrada(f.estado)) {
      const r = resumen(f.estado, null, nombres[0]);
      filas.push({ codigo, nombre: f.nombre, estado: f.estado, foro_abierto: !!f.foro_url, ...r, revisada: false });
      resultados.push({ codigo, estado_foro: r.estado_foro });
      continue;
    }
    let revision: { error?: boolean; tieneForo: boolean; hallazgos: ReturnType<typeof analizar> };
    try {
      const { aclaraciones, tieneForo } = await aclaracionesDe(s, f);
      revision = { tieneForo, hallazgos: analizar(aclaraciones, variantes) };
    } catch (_) {
      revision = { error: true, tieneForo: false, hallazgos: [] };
    }
    const r = resumen(f.estado, revision, nombres[0]);
    filas.push({
      codigo, nombre: f.nombre, estado: f.estado, foro_abierto: !!f.foro_url, ...r,
      revisada: !revision.error, hallazgos: revision.hallazgos, cliente: f.cliente, url_ficha: f.url_ficha,
    });
    resultados.push({ codigo, estado_foro: r.estado_foro });
  }
  if (filas.length) await rpc("foros_aplicar_revision", { p_empresa: ctx.empresa_id, p_filas: filas }, {});
  return json({ resultados });
}

async function mensajes(codigo: string) {
  const s = new Sesion();
  try {
    const f = await datosFicha(s, codigo);
    const { aclaraciones } = await aclaracionesDe(s, f);
    return json({
      codigo, nombre: f.nombre, cliente: f.cliente, estado: f.estado, url_ficha: f.url_ficha,
      aclaraciones: aclaraciones.map((a) => ({
        pregunta: String(a.Nombre ?? "").trim(),
        proveedor: String(a.Proveedor ?? "").trim(),
        fecha: String(a.FechaPregunta ?? ""),
        a_tiempo: !!a.ATiempoResponder,
        respuestas: (a.Respuesta ?? []).map((r) => ({
          proveedor: String(r.Proveedor ?? "").trim(),
          texto: String(r.Descripcion ?? "").trim(),
          fecha: String(r.FechaRespuesta ?? r.Fecha ?? ""),
        })),
      })),
    });
  } catch (_) {
    return json({ error: "No se pudo leer el foro en Mercado Público. Intente en un momento." }, 502);
  }
}

const CODIGO_RE = /^\d+-\d+-[A-Z]+\d+$/;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Método no permitido" }, 405);

  let cuerpo: { accion?: string; codigos?: unknown; codigo?: unknown } = {};
  try { cuerpo = await req.json(); } catch (_) { /* sin cuerpo */ }

  try {
    if (cuerpo.accion === "mensajes") {
      const codigo = String(cuerpo.codigo ?? "").trim().toUpperCase();
      if (!CODIGO_RE.test(codigo)) return json({ error: "Ese ID de licitación no se entiende." }, 400);
      if ((await rpc<boolean>("mp_acceso", {}, { req, esquema: "core" })) !== true) throw Object.assign(new Error(""), { status: 401 });
      return await mensajes(codigo);
    }
    if (cuerpo.accion === "revisar") {
      const codigos = (Array.isArray(cuerpo.codigos) ? cuerpo.codigos : []).map((c) => String(c).trim().toUpperCase())
        .filter((c) => CODIGO_RE.test(c));
      if (!codigos.length) return json({ resultados: [] });
      if (codigos.length > MAX_CODIGOS) return json({ error: `Máximo ${MAX_CODIGOS} por llamada.` }, 400);
      return await revisar(req, codigos);
    }
    return json({ error: "Acción desconocida" }, 400);
  } catch (e) {
    const status = (e as { status?: number }).status ?? 500;
    const mensaje = String((e as Error).message ?? "");
    if (status === 401) return json({ error: "Su sesión no entra a MP Reader. Vuelva a iniciar sesión." }, 401);
    if (status === 403) return json({ error: mensaje || "Su sesión no entra a MP Reader. Vuelva a iniciar sesión." }, 403);
    return json({ error: mensaje && status < 500 ? mensaje : "No se pudo completar la revisión. Intente en un momento." }, status < 500 ? 400 : 500);
  }
});
