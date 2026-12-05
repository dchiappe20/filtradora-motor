// clientes-web — Buscar compradores para el módulo Clientes de MP Reader web.
//
// POR QUÉ EXISTE
//
// El escritorio le pregunta directamente al autocompletado del buscador de
// Mercado Público (el campo «Organismo comprador»), que conoce a todos los
// organismos del Estado. Un navegador no puede hacerlo desde mp.rendapps.cl: el
// portal sólo acepta su propio origen. Esta función hace esa misma consulta.
//
// QUÉ HACE
//
//   · POST {q}: hasta 25 compradores que encajan, [{rut, nombre}], un nombre
//     por RUT (el más largo, que es el oficial), en orden alfabético.
//   · Exige una sesión que entre a MP Reader: se pregunta a la base con el
//     token de la persona (`core.mp_acceso`). Por eso verify_jwt = false: el
//     navegador manda antes un OPTIONS sin token (CORS) y hay que contestarlo.
//   · No usa el ticket de Mercado Público ni guarda nada.

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const CLAVE_BUSCADOR = Deno.env.get("MP_BUSCADOR_API_KEY") ?? "";
const URL_ORGANISMOS = "https://api.buscador.mercadopublico.cl/filtros/organismo-comprador";
const TIMEOUT_MS = 20_000;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (cuerpo: unknown, status = 200) =>
  new Response(JSON.stringify(cuerpo), { status, headers: { ...CORS, "Content-Type": "application/json" } });

/** '61.606.606-4' -> '616066064'. */
const normalizarRut = (t: unknown) => String(t ?? "").toUpperCase().replace(/[^0-9K]/g, "");

/** '616066064' -> '61.606.606-4': el autocompletado por RUT sólo responde con puntos. */
function formatearRut(t: string): string {
  const l = normalizarRut(t);
  if (l.length < 2) return l;
  const cuerpo = l.slice(0, -1).replace(/\B(?=(\d{3})+(?!\d))/g, ".");
  return `${cuerpo}-${l.slice(-1)}`;
}

const plano = (t: string) => t.normalize("NFKD").replace(/[̀-ͯ]/g, "").toLowerCase().trim();

/** ¿Esta sesión entra a MP Reader? Lo dice la base con el token de la persona. */
async function tieneAcceso(req: Request): Promise<boolean> {
  const auth = req.headers.get("Authorization") ?? "";
  const apikey = req.headers.get("apikey") ?? "";
  if (!auth.startsWith("Bearer ") || !apikey) return false;
  try {
    const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/mp_acceso`, {
      method: "POST",
      headers: { apikey, Authorization: auth, "Content-Type": "application/json", "Content-Profile": "core" },
      body: "{}",
    });
    return r.ok && (await r.json()) === true;
  } catch (_) {
    return false;
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Método no permitido" }, 405);
  if (!(await tieneAcceso(req))) return json({ error: "Su sesión no entra a MP Reader. Vuelva a iniciar sesión." }, 401);
  if (!CLAVE_BUSCADOR) return json({ error: "El buscador no está disponible ahora." }, 503);

  let q = "";
  try {
    q = String(((await req.json()) as { q?: unknown }).q ?? "").trim().slice(0, 80);
  } catch (_) { /* sin cuerpo */ }
  if (!q) return json({ resultados: [] });

  // Igual que clientes_api.buscar_organismos: si es casi todo números, es un RUT.
  const digitos = (q.match(/\d/g) ?? []).length;
  const porRut = digitos >= Math.max(2, q.replace(/\s/g, "").length - 3);
  const params = new URLSearchParams(porRut ? { rut: formatearRut(q) } : { q, org_class: "2" });

  let filas: { rut?: unknown; text?: unknown }[] = [];
  try {
    const r = await fetch(`${URL_ORGANISMOS}?${params}`, {
      headers: {
        "x-api-key": CLAVE_BUSCADOR,
        Referer: "https://buscador.mercadopublico.cl/",
        Origin: "https://buscador.mercadopublico.cl",
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
      },
      signal: AbortSignal.timeout(TIMEOUT_MS),
    });
    if (!r.ok) return json({ error: "El buscador de Mercado Público no respondió. Intente en un momento." }, 502);
    filas = ((await r.json()) as { payload?: typeof filas }).payload ?? [];
  } catch (_) {
    return json({ error: "El buscador de Mercado Público no respondió. Intente en un momento." }, 502);
  }

  // El portal repite organismos con nombres distintos: uno por RUT, el más largo.
  const porRutVisto = new Map<string, { rut: string; nombre: string }>();
  for (const f of filas) {
    const rut = normalizarRut(f.rut);
    const nombre = String(f.text ?? "").trim();
    if (!rut || !nombre) continue;
    const actual = porRutVisto.get(rut);
    if (!actual || nombre.length > actual.nombre.length) porRutVisto.set(rut, { rut, nombre });
  }
  const resultados = [...porRutVisto.values()].sort((a, b) => plano(a.nombre).localeCompare(plano(b.nombre))).slice(0, 25);
  return json({ resultados });
});
