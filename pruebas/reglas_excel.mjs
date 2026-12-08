// reglas_excel.mjs — Corre las reglas de MP Reader web (reglas.ts, copia de la
// web) sobre los textos de datos.json y deja qué filas calza cada una.
// Lo llama pruebas/equivalencia_excel.py; necesita Node 22.6+ (tipos borrados).
import { readFileSync, writeFileSync } from 'node:fs';
import { compilar, normalizarTexto, partesRegla } from './reglas.ts';

const [entrada, salida] = process.argv.slice(2);
const { textos, reglas } = JSON.parse(readFileSync(entrada, 'utf8'));
const norm = textos.map(normalizarTexto);
const res = {};
for (const r of reglas) {
  if (!partesRegla(r).length) { res[r] = null; continue; }
  const [c] = compilar([r]);
  const idx = [];
  norm.forEach((t, i) => { if (c.partes.every((p) => p.test(t))) idx.push(i); });
  res[r] = idx;
}
writeFileSync(salida, JSON.stringify(res));
