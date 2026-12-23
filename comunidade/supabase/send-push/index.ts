// Notificação de post novo (em lotes) ou de pergunta respondida (só para quem perguntou). Só admin chama.
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type" };
const LOTE = 200;
type Alvo = { endpoint: string; p256dh: string; auth: string };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });

  const url = Deno.env.get("SUPABASE_URL")!;
  const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const asUser = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
  const { data: isAdmin } = await asUser.rpc("is_admin");
  if (!isAdmin) return json({ error: "só admin" }, 403);

  const cfg = async (k: string) => Deno.env.get(k) || (await admin.rpc("config_privada", { p_chave: k })).data as string | null;
  const pub = await cfg("VAPID_PUBLIC_KEY"), priv = await cfg("VAPID_PRIVATE_KEY");
  if (!pub || !priv) return json({ error: "notificações ainda não configuradas" }, 500);
  webpush.setVapidDetails("mailto:contato@caiocalderaro.com.br", pub, priv);

  const { post_id, pergunta_id, depois } = await req.json().catch(() => ({}));
  let subs: Alvo[] = [], aviso: { title: string; body: string; url: string };

  if (pergunta_id) {
    const { data, error } = await admin.rpc("dono_da_pergunta", { p_id: pergunta_id });
    if (error) return json({ error: "falha ao ler a pergunta" }, 500);
    if (!data?.length) return json({ sent: 0, proximo: null });
    subs = data;
    aviso = { title: "Caio respondeu sua pergunta", body: String(data[0].answer).slice(0, 140), url: `./#/c/${data[0].community_id}/caixinha` };
  } else {
    const { data: post } = await admin.from("posts").select("id, title, body, community_id, kind").eq("id", post_id).maybeSingle();
    if (!post) return json({ error: "post não encontrado" }, 404);
    const { data, error } = await admin.rpc("push_alvos", { p_community: post.community_id, p_depois: depois ?? null, p_limite: LOTE });
    if (error) return json({ error: "falha ao ler a lista" }, 500);
    subs = data ?? [];
    aviso = {
      title: post.title || "Caio Calderaro",
      body: (post.body || (post.kind === "enquete" ? "Enquete nova. Vota aqui." : "")).slice(0, 140),
      url: post.community_id ? `./#/c/${post.community_id}/${post.kind === "material" ? "materiais" : "avisos"}` : post.kind === "gratis" ? "./#/gratis" : "./#/canal",
    };
  }

  const payload = JSON.stringify(aviso);
  let sent = 0;
  await Promise.all(subs.map(async (s) => {
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { timeout: 10000 });
      sent++;
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) await admin.from("push_subscriptions").delete().eq("endpoint", s.endpoint);
    }
  }));
  return json({ sent, proximo: !pergunta_id && subs.length === LOTE ? subs[subs.length - 1].endpoint : null });
});
