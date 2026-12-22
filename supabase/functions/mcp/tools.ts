// Cómo se presentan las herramientas. Qué permiso pide cada una lo decide la
// base (mcp.tools() en la migración 0050), no este archivo.

import * as z from "zod";

type Tool = { title: string; description: string; input: z.ZodObject; writes?: boolean };

const texto = (d: string) => z.string().max(200).optional().describe(d);
const desde = z.number().int().min(0).optional().describe("Para seguir una lista: el valor «siguiente» de la respuesta anterior.");
const limite = (max: number) => z.number().int().min(1).max(max).optional().describe(`Cuántos resultados, hasta ${max}. Por defecto, 10.`);
const estadoContenido = z.enum(["publicado", "borrador", "todos"]).optional()
  .describe("Por defecto, publicado. Los borradores necesitan un permiso aparte.");
const estadoPedido = z.enum(["pendiente", "enviado", "cancelado", "completado"]);
const pedido = z.string().min(8).max(36).describe("Referencia del pedido, por ejemplo a1b2c3d4.");

export const TOOLS: Record<string, Tool> = {
  leer_guia: {
    title: "Leer una guía",
    description: "Devuelve una guía de trabajo de la editorial. Sin argumentos, lista las disponibles.",
    input: z.object({ guia: texto("Nombre de la guía.") }),
  },
  resumen_catalogo: {
    title: "Resumen del catálogo",
    description: "Cuántos libros hay publicados, por categoría y por colección, y cuántos no tienen precio.",
    input: z.object({}),
  },
  buscar_libros: {
    title: "Buscar libros",
    description: "Busca en el catálogo por título, subtítulo, autor o ISBN, sin distinguir tildes. Devuelve precio y enlace. Sin argumentos, lista los más recientes.",
    input: z.object({
      consulta: texto("Palabras del título, el autor o el ISBN."),
      autor: texto("Nombre del autor."),
      categoria: texto("Nombre de la categoría."),
      coleccion: texto("Nombre de la colección."),
      estado: estadoContenido,
      desde,
      limite: limite(10),
    }),
  },
  ver_libro: {
    title: "Ver un libro",
    description: "Ficha completa de un libro: descripción, precio, ISBN, páginas, autores, traductores y prologuistas.",
    input: z.object({ libro: z.string().min(1).max(200).describe("El slug que da buscar_libros, o el ISBN.") }),
  },
  buscar_autores: {
    title: "Buscar autores",
    description: "Autores, traductores, prologuistas y colaboradores de la editorial, con sus libros.",
    input: z.object({ consulta: texto("Nombre de la persona."), desde, limite: limite(10) }),
  },
  buscar_articulos: {
    title: "Buscar artículos",
    description: "Busca publicaciones del sitio (ensayos, poemas, reseñas) por título, extracto, autor o etiqueta.",
    input: z.object({
      consulta: texto("Palabras que buscar."),
      categoria: texto("Nombre de la categoría."),
      estado: estadoContenido,
      desde,
      limite: limite(10),
    }),
  },
  ver_articulo: {
    title: "Ver un artículo",
    description: "Texto de un artículo en Markdown, por partes de 5.000 caracteres.",
    input: z.object({
      articulo: z.string().min(1).max(200).describe("El slug que da buscar_articulos."),
      parte: z.number().int().min(1).optional().describe("Qué parte leer. Por defecto, la 1."),
    }),
  },
  listar_pedidos: {
    title: "Listar pedidos",
    description: "Pedidos de la tienda, del más nuevo al más antiguo: estado, total y nombre de pila del cliente. Sin datos de contacto.",
    input: z.object({
      estado: estadoPedido.optional(),
      desde_fecha: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional().describe("Solo desde esta fecha (AAAA-MM-DD, hora de Colombia)."),
      desde,
      limite: limite(20),
    }),
  },
  ver_pedido: {
    title: "Ver un pedido",
    description: "Un pedido con sus libros, cantidades y precios, de 20 en 20 libros. Sin datos de contacto; dice si el cliente dejó notas.",
    input: z.object({ pedido, desde }),
  },
  resumen_pedidos: {
    title: "Resumen de pedidos",
    description: "Pedidos y total por estado, y los libros más pedidos, en los últimos días.",
    input: z.object({ dias: z.number().int().min(1).max(365).optional().describe("Cuántos días hacia atrás. Por defecto, 30.") }),
  },
  ver_contacto_pedido: {
    title: "Ver el contacto de un pedido",
    description: "Nombre completo, email, teléfono y notas del cliente de un pedido. Son datos personales: úsalos solo para atender ese pedido.",
    input: z.object({ pedido }),
  },
  cambiar_estado_pedido: {
    title: "Cambiar el estado de un pedido",
    description: "Cambia el estado de un pedido. Modifica datos reales: confirma antes con la persona la referencia y el estado nuevo.",
    input: z.object({ pedido, estado: estadoPedido }),
    writes: true,
  },
};
