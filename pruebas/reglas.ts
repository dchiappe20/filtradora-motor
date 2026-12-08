// COPIA de mp-reader-web/lib/reglas.ts (MP Reader web, Filtrar Excel). No editar aquí: cambiarla allá y volver a copiarla.
// reglas.ts — Las reglas de filtro en el navegador (fase 6d, Filtrar Excel).
//
// Port fiel de processor.py del escritorio (obtener_partes_regla,
// token_a_regex, filtrar_licitaciones): el mismo Excel con las mismas reglas
// tiene que dar las mismas filas que en el escritorio.
//
// Lo delicado: en Python `\b` y `\w` entienden Unicode (ñ, tildes, ü); en
// JavaScript son sólo ASCII aunque se use la bandera `u`. Aquí se arman con
// clases Unicode (`W`) y un borde exacto (`B`): hay borde donde cambia de
// «carácter de palabra» a «no de palabra», igual que `\b` de Python.
//
// OJO: este archivo se copia tal cual en el repo del motor
// (pruebas/reglas.ts), donde la prueba «Equivalencia Filtrar Excel» lo compara
// con Python sobre toda la copia. Si se cambia aquí, se cambia allá.

/** `\w` de Python: letras, números y guion bajo de cualquier alfabeto. */
const W = '[\\p{L}\\p{N}_]';
/** `\b` de Python. */
const B = `(?:(?<=${W})(?!${W})|(?<!${W})(?=${W}))`;

const TILDES: Record<string, string> = { á: 'a', é: 'e', í: 'i', ó: 'o', ú: 'u', ä: 'a', ë: 'e', ï: 'i', ö: 'o', ü: 'u' };

/** processor.quitar_tildes (para las reglas). */
export const quitarTildes = (t: string) => t.replace(/[áéíóúäëïöü]/g, (c) => TILDES[c]);

/** Lo que hace filtrar_licitaciones con el texto de la fila: minúsculas y sin á é í ó ú (la ü queda). */
export const normalizarTexto = (t: string) =>
  t.toLowerCase().replace(/[áéíóú]/g, (c) => TILDES[c]);

/** re.escape: en modo `u` sólo se pueden escapar los caracteres de sintaxis. */
const escapar = (t: string) => t.replace(/[\\^$.*+?()[\]{}|/]/g, '\\$&');

/** processor.token_a_regex */
export function tokenARegex(token: string): string | null {
  const t = quitarTildes(token.trim().toLowerCase());
  if (!t) return null;
  if (t.startsWith('(') && t.endsWith(')')) {
    const partes = t.slice(1, -1).split(',').map((p) => p.trim()).filter(Boolean);
    if (!partes.length) return null;
    const sub = partes.map(tokenARegex).filter((r): r is string => !!r);
    return `(?:${sub.join('|')})`;
  }
  if (t.endsWith('*')) return `${B}${escapar(t.slice(0, -1))}${W}*`;
  if (t.startsWith('*')) return `${W}*${escapar(t.slice(1))}${B}`;
  return `${B}${escapar(t)}${B}`;
}

/** processor.obtener_partes_regla: `(\([^\)]+\)|[\w\*]+)` con \w Unicode. */
export function partesRegla(regla: string): string[] {
  if (!regla.trim()) return [];
  const tokens = regla.match(/\([^)]+\)|[\p{L}\p{N}_*]+/gu) ?? [];
  return tokens.map(tokenARegex).filter((r): r is string => !!r);
}

export type ReglaCompilada = { texto: string; partes: RegExp[] };

export function compilar(reglas: string[]): ReglaCompilada[] {
  return reglas
    .map((texto) => ({ texto, partes: partesRegla(texto).map((p) => new RegExp(p, 'u')) }))
    .filter((r) => r.partes.length > 0);
}

/** La primera regla que calza con el texto (ya normalizado), o null. */
export function primeraQueCalza(texto: string, reglas: ReglaCompilada[]): ReglaCompilada | null {
  for (const r of reglas) if (r.partes.every((p) => p.test(texto))) return r;
  return null;
}

/** Lo que calzó de cada parte (como el «DETALLE_COINCIDENCIA» del escritorio). */
export function trozos(texto: string, regla: ReglaCompilada): string[] {
  return [...new Set(regla.partes.map((p) => p.exec(texto)?.[0] ?? '').filter(Boolean))];
}
