// Pruebas de la lógica de precios de submit-order.
// Correr con:  node --test supabase/functions/submit-order/pricing.test.ts
// (Node ≥ 22.18 quita los tipos de TS sin flags; no hace falta Deno.)
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  buildLineItems,
  buildWhatsappMessage,
  catalogUnitPrice,
  formatCurrency,
  type CatalogBook,
} from "./pricing.ts";

const norm = (s: string) => s.replace(/[  ]/g, " ");

const ruinas: CatalogBook = {
  id: "477e9bbe-259c-4c26-afed-5b7e8d6d21b1",
  slug: "el-pensamiento-en-ruinas",
  title: "El pensamiento en ruinas",
  isbn: "9786280247977",
  cover_image_url: null,
  price_amount: "50000.00", // así llega numeric(12,2) desde PostgREST
  price_currency: "COP",
};

test("formatCurrency COP: punto de miles, sin decimales", () => {
  assert.equal(norm(formatCurrency(50000, "COP")), "$ 50.000");
  assert.equal(norm(formatCurrency(100000, "COP")), "$ 100.000");
});

test("catalogUnitPrice: lee numeric de Postgres como entero", () => {
  assert.deepEqual(catalogUnitPrice(ruinas), { ok: true, value: 50000 });
  assert.deepEqual(catalogUnitPrice({ ...ruinas, price_amount: 50000 }), { ok: true, value: 50000 });
  assert.deepEqual(catalogUnitPrice({ ...ruinas, price_amount: null }), { ok: true, value: null });
});

test("catalogUnitPrice: rechaza 0, negativo, decimales y < 1000 COP", () => {
  for (const [price, reason] of [
    [0, "zero"],
    [-50000, "negative"],
    [50000.5, "not_integer"],
    [50, "below_min"], // el caso del pedido 2a7a65ce
    ["50.000", "below_min"], // un precio ya formateado jamás debe pasar
    ["$ 50.000", "not_a_number"],
  ] as const) {
    const r = catalogUnitPrice({ ...ruinas, price_amount: price });
    assert.equal(r.ok, false, `debería rechazar ${price}`);
    if (!r.ok) assert.equal(r.issue.reason, reason);
  }
});

test("pedido: precio guardado y mensaje de WhatsApp coinciden con el catálogo", () => {
  const catalog = new Map([[ruinas.slug, ruinas]]);
  for (const quantity of [1, 2]) {
    const built = buildLineItems([{ slug: ruinas.slug, quantity }], catalog);
    assert.ok(built.ok);
    if (!built.ok) return;

    // Lo que index.ts inserta en purchase_intent_items / purchase_intents.
    const li = built.lineItems[0];
    assert.equal(li.unitPrice, 50000);
    assert.equal(built.total, 50000 * quantity);
    assert.equal(built.currency, "COP");
    assert.ok(Number.isInteger(li.unitPrice) && Number.isInteger(built.total));

    const msg = norm(
      buildWhatsappMessage({
        fullName: "Cliente de prueba",
        lineItems: built.lineItems,
        total: built.total,
        currency: built.currency,
        phone: null,
        notes: null,
      }),
    );
    const montos = msg.match(/\$ [\d.]+/g);
    assert.deepEqual(montos, [
      norm(formatCurrency(50000, "COP")),
      norm(formatCurrency(50000 * quantity, "COP")),
    ]);
    assert.ok(!/\$ 50\b(?!\.)/.test(msg), "el mensaje no puede decir «$ 50»");
  }
});

test("pedido: libro con precio mal cargado (50) no crea pedido", () => {
  const catalog = new Map([[ruinas.slug, { ...ruinas, price_amount: "50.00" }]]);
  const built = buildLineItems([{ slug: ruinas.slug, quantity: 1 }], catalog);
  assert.equal(built.ok, false);
  if (!built.ok) assert.equal(built.error, "invalid_book_price");
});

test("pedido: libro inexistente → book_not_found", () => {
  const built = buildLineItems([{ slug: "no-existe", quantity: 1 }], new Map());
  assert.deepEqual(built, { ok: false, error: "book_not_found", slug: "no-existe" });
});

test("pedido: libro sin precio sigue como «consultar precio»", () => {
  const catalog = new Map([[ruinas.slug, { ...ruinas, price_amount: null }]]);
  const built = buildLineItems([{ slug: ruinas.slug, quantity: 1 }], catalog);
  assert.ok(built.ok);
  if (!built.ok) return;
  assert.equal(built.lineItems[0].unitPrice, null);
  assert.equal(built.total, 0);
  const msg = buildWhatsappMessage({ fullName: "X", lineItems: built.lineItems, total: 0, currency: "COP", phone: null, notes: null });
  assert.match(msg, /consultar precio/);
  assert.doesNotMatch(msg, /Total estimado/);
});
