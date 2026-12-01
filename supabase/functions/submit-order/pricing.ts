// Lógica pura de precios del pedido: sin red ni base, para poder
// probarla. Colocada junto a index.ts (no en _shared/) porque el deploy
// por MCP aplana los archivos.
//
// Reglas:
// - El precio unitario sale SIEMPRE de books.price_amount (la base),
//   nunca del cliente.
// - Los montos en COP son enteros. El formato «$ 50.000» es solo para
//   mostrar y nunca se vuelve a convertir a número.
// - Un precio de catálogo 0, negativo, con decimales o absurdamente
//   bajo (< MIN_PRICE_COP) se rechaza: el pedido no se crea. Así un
//   error de tipeo en el CMS (p. ej. «50.000» guardado como 50) no
//   termina en un pedido ni en un WhatsApp con «$ 50».

export const MIN_PRICE_COP = 1000;

export type CatalogBook = {
  id: string;
  slug: string;
  title: string;
  isbn: string | null;
  cover_image_url: string | null;
  price_amount: number | string | null; // numeric de Postgres puede llegar como string
  price_currency: string | null;
};

export type LineItem = {
  book: CatalogBook;
  quantity: number;
  /** Precio unitario entero en COP tomado del catálogo, o null si el libro es «consultar precio». */
  unitPrice: number | null;
  subtotal: number;
};

export type PriceIssue = { slug: string; reason: "zero" | "negative" | "not_integer" | "below_min" | "not_a_number" };

/** Normaliza y valida el precio de catálogo. null = libro sin precio («consultar precio»). */
export function catalogUnitPrice(
  book: Pick<CatalogBook, "slug" | "price_amount" | "price_currency">,
): { ok: true; value: number | null } | { ok: false; issue: PriceIssue } {
  if (book.price_amount == null) return { ok: true, value: null };
  // Postgres numeric → "50000.00" o 50000. Ojo: no es un precio
  // formateado, así que Number() es seguro aquí.
  const n = typeof book.price_amount === "number" ? book.price_amount : Number(book.price_amount);
  const slug = book.slug;
  if (!Number.isFinite(n)) return { ok: false, issue: { slug, reason: "not_a_number" } };
  if (n === 0) return { ok: false, issue: { slug, reason: "zero" } };
  if (n < 0) return { ok: false, issue: { slug, reason: "negative" } };
  const currency = book.price_currency || "COP";
  if (currency === "COP") {
    if (!Number.isInteger(n)) return { ok: false, issue: { slug, reason: "not_integer" } };
    if (n < MIN_PRICE_COP) return { ok: false, issue: { slug, reason: "below_min" } };
  }
  return { ok: true, value: n };
}

/** Arma las líneas del pedido a partir del catálogo. Devuelve los problemas de precio si los hay. */
export function buildLineItems(
  cart: Array<{ slug: string; quantity: number }>,
  bookBySlug: Map<string, CatalogBook>,
):
  | { ok: true; lineItems: LineItem[]; total: number; currency: string }
  | { ok: false; error: "book_not_found"; slug: string }
  | { ok: false; error: "invalid_book_price"; issues: PriceIssue[] } {
  const lineItems: LineItem[] = [];
  const issues: PriceIssue[] = [];
  for (const ci of cart) {
    const book = bookBySlug.get(ci.slug);
    if (!book) return { ok: false, error: "book_not_found", slug: ci.slug };
    const p = catalogUnitPrice(book);
    if (!p.ok) {
      issues.push(p.issue);
      continue;
    }
    const unitPrice = p.value;
    lineItems.push({ book, quantity: ci.quantity, unitPrice, subtotal: (unitPrice ?? 0) * ci.quantity });
  }
  if (issues.length) return { ok: false, error: "invalid_book_price", issues };
  const currency = lineItems[0]?.book.price_currency || "COP";
  const total = lineItems.reduce((s, li) => s + li.subtotal, 0);
  return { ok: true, lineItems, total, currency };
}

export function formatCurrency(amount: number, currency: string): string {
  if (currency === "COP") {
    return new Intl.NumberFormat("es-CO", {
      style: "currency",
      currency: "COP",
      maximumFractionDigits: 0,
    }).format(amount);
  }
  return new Intl.NumberFormat("es-CO", { style: "currency", currency }).format(amount);
}

/** Mensaje de WhatsApp. Usa los mismos enteros que se guardan en la base. */
export function buildWhatsappMessage(opts: {
  fullName: string;
  lineItems: LineItem[];
  total: number;
  currency: string;
  phone: string | null;
  notes: string | null;
}): string {
  const { fullName, lineItems, total, currency, phone, notes } = opts;
  const lines: string[] = [];
  lines.push(`Hola, soy ${fullName}.`);
  lines.push("Me interesan los siguientes libros:");
  lines.push("");
  for (const li of lineItems) {
    const price = li.unitPrice != null
      ? formatCurrency(li.unitPrice, li.book.price_currency || "COP")
      : "consultar precio";
    const qty = li.quantity > 1 ? ` × ${li.quantity}` : "";
    lines.push(`• ${li.book.title}${qty} — ${price}`);
  }
  lines.push("");
  if (lineItems.some((li) => li.unitPrice != null)) {
    lines.push(`Total estimado: ${formatCurrency(total, currency)}`);
    lines.push("");
  }
  if (phone) lines.push(`Teléfono: ${phone}`);
  if (notes) {
    lines.push("");
    lines.push(`Notas: ${notes}`);
  }
  return lines.join("\n");
}
