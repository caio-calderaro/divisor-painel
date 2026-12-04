// Links públicos dos e-mails:
//   GET  /track/o?m=&s=        pixel de abertura
//   GET  /track/c?m=&u=&s=     clique (registra e redireciona)
//   POST /track/u?m=&s=        descadastro (1 clique do Gmail/Yahoo e botão da página de saída)
//   GET  /track/u?m=&s=        manda para a página de saída (que pede confirmação)
import { db, env, json, verify } from "../_shared/common.ts";

const GIF = Uint8Array.from(atob("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"), (c) => c.charCodeAt(0));
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const cors = {
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "POST, OPTIONS",
  "access-control-allow-headers": "content-type",
};

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const route = url.pathname.replace(/\/+$/, "").split("/").pop();
  const m = url.searchParams.get("m") ?? "";
  const s = url.searchParams.get("s");
  const valid = UUID.test(m);

  if (req.method === "OPTIONS") return new Response(null, { headers: cors });

  if (route === "o") {
    if (valid && await verify(s, "o", m)) {
      await db().rpc("track_event", { p_message_id: m, p_type: "open" });
    }
    return new Response(GIF, {
      headers: { "content-type": "image/gif", "cache-control": "no-store, max-age=0" },
    });
  }

  if (route === "c") {
    const target = url.searchParams.get("u") ?? "";
    if (!valid || !/^https?:\/\//i.test(target) || !(await verify(s, "c", m, target))) {
      return new Response("link inválido", { status: 400 });
    }
    await db().rpc("track_event", { p_message_id: m, p_type: "click", p_url: target });
    return Response.redirect(target, 302);
  }

  if (route === "u") {
    if (req.method === "GET") {
      const page = env("UNSUB_PAGE_URL");
      return Response.redirect(`${page}${page.includes("?") ? "&" : "?"}m=${m}&s=${s ?? ""}`, 302);
    }
    if (req.method === "POST") {
      if (!valid || !(await verify(s, "u", m))) return json({ ok: false }, 400, cors);
      const { error } = await db().rpc("track_event", { p_message_id: m, p_type: "unsubscribe" });
      return json({ ok: !error }, error ? 500 : 200, cors);
    }
  }

  return new Response("não encontrado", { status: 404 });
});
