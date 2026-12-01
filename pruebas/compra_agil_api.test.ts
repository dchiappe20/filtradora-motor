// compra_agil_api.test.ts — Las fechas de la API v2 de Compra Ágil.
//
// La API sólo acepta `cambio_desde` en hora de Chile y sin zona, y sus fechas
// dicen «Z» aunque sean hora de Chile. Un error aquí no se nota: la API
// contesta 0 resultados o resultados corridos y la prueba parecería sana.
//
// Uso:  node --test pruebas/compra_agil_api.test.ts

import { test } from "node:test";
import assert from "node:assert/strict";

(globalThis as any).Deno = { env: { get: () => "" }, serve: () => {} };
const { cambioDesde, ultimoCambio } = await import("../supabase/functions/compra-agil-api/index.ts");

test("cambio_desde: sin zona, con el solape restado", () => {
  assert.equal(cambioDesde("2026-12-01T15:30:00", 2), "2026-12-01T15:28:00");
  assert.equal(cambioDesde("2026-12-01 15:30:00.123", 2), "2026-12-01T15:28:00");
  assert.equal(cambioDesde("2026-12-01T00:01:00", 2), "2026-11-30T23:59:00");
  assert.equal(cambioDesde("2026-12-01T15:30:00Z", 0), "2026-12-01T15:30:00");
});

test("cambio_desde: un cursor roto no se manda", () => {
  assert.throws(() => cambioDesde("ayer"));
});

test("último cambio: el mayor, sin la «Z» falsa", () => {
  const items = [
    { fechas: { fecha_ultimo_cambio: "2026-12-01T15:45:00.657Z" } },
    { fechas: { fecha_ultimo_cambio: "2026-12-01T15:47:10.001Z" } },
    { fechas: {} },
    { codigo: "x" },
  ];
  assert.equal(ultimoCambio(items), "2026-12-01T15:47:10");
  assert.equal(ultimoCambio([]), null);
});
