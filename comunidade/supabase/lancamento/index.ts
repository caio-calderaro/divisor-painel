// GET  = manifesto do app do lead (no iPhone, o app instalado não enxerga o login do Safari; o endereço inicial leva o acesso).
// POST = manda a notificação de um aviso do lançamento, em lotes. Só admin.
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
const LOTE = 200;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const url = Deno.env.get("SUPABASE_URL")!;
  const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

  if (req.method === "GET") {
    const q = new URL(req.url).searchParams;
    const g = q.get("g") ?? "", t = q.get("t") ?? "", base = q.get("base") ?? "";
    if (!/^[a-z0-9-]{2,60}$/.test(g) || !/^[a-f0-9]{0,64}$/.test(t) || !/^https?:\/\/[^\s?#]+\/$/.test(base)) return json({ error: "inválido" }, 400);
    const { data: l } = await admin.from("launches").select("name").eq("slug", g).maybeSingle();
    if (!l) return json({ error: "não existe" }, 404);
    return new Response(JSON.stringify({
      id: `${base}?g=${g}`, name: l.name, short_name: l.name.slice(0, 24), start_url: `${base}?g=${g}${t ? `&t=${t}` : ""}`, scope: base,
      display: "standalone", background_color: "#F5F6F2", theme_color: "#0F6E45",
      icons: [{ src: `${base}../icon-192.png`, sizes: "192x192", type: "image/png" }, { src: `${base}../icon-512.png`, sizes: "512x512", type: "image/png", purpose: "any maskable" }],
    }), { headers: { ...cors, "Content-Type": "application/manifest+json", "Cache-Control": "no-store" } });
  }
  if (req.method !== "POST") return json({ error: "método" }, 405);

  const asUser = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
  const { data: isAdmin } = await asUser.rpc("is_admin");
  if (!isAdmin) return json({ error: "só admin" }, 403);

  const cfg = async (k: string) => Deno.env.get(k) || (await admin.rpc("config_privada", { p_chave: k })).data as string | null;
  const pub = await cfg("VAPID_PUBLIC_KEY"), priv = await cfg("VAPID_PRIVATE_KEY");
  if (!pub || !priv) return json({ error: "notificações ainda não configuradas" }, 500);
  webpush.setVapidDetails("mailto:contato@caiocalderaro.com.br", pub, priv);

  const { post_id, depois } = await req.json().catch(() => ({}));
  const { data: post } = await admin.from("launch_posts").select("body, launch_id, launches(name, slug)").eq("id", post_id).maybeSingle();
  if (!post) return json({ error: "aviso não encontrado" }, 404);
  const l = post.launches as unknown as { name: string; slug: string };

  const { data: subs, error } = await admin.from("launch_push").select("endpoint, p256dh, auth").eq("launch_id", post.launch_id)
    .gt("endpoint", String(depois ?? "")).order("endpoint").limit(LOTE);
  if (error) return json({ error: "falha ao ler a lista" }, 500);
  const payload = JSON.stringify({ title: l.name, body: (post.body ?? "Tem conteúdo novo pra você.").slice(0, 140), url: `./?g=${l.slug}` });
  let sent = 0;
  await Promise.all((subs ?? []).map(async (s) => {
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { timeout: 10000 });
      sent++;
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) await admin.from("launch_push").delete().eq("endpoint", s.endpoint);
    }
  }));
  return json({ sent, proximo: subs && subs.length === LOTE ? subs[subs.length - 1].endpoint : null });
});
