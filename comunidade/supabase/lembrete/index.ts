// Lembra o Caio do post do dia (segunda, quarta e sexta). Chamada só pelo agendador, com a chave dele.
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const DIAS: Record<number, [string, string, string]> = {
  1: ["Dia do Produto da semana", "Toca aqui que o post já abre montado.", "./#/postar?m=produto"],
  3: ["Dia da Caixinha", "Veja as perguntas mais votadas e responda.", "./#/c/geral/caixinha"],
  5: ["Dia do Placar da semana", "Chama a turma para marcar o que fez.", "./#/postar?m=placar"],
};

Deno.serve(async (req) => {
  const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const cfg = async (k: string) => Deno.env.get(k) || (await admin.rpc("config_privada", { p_chave: k })).data as string | null;
  const chave = await cfg("CRON_LEMBRETE");
  if (!chave || req.headers.get("x-cron-secret") !== chave) return json({ error: "não autorizado" }, 401);

  const dia = new Date(Date.now() - 3 * 3600e3).getUTCDay();
  const d = DIAS[dia];
  if (!d) return json({ sent: 0, dia });
  const pub = await cfg("VAPID_PUBLIC_KEY"), priv = await cfg("VAPID_PRIVATE_KEY");
  if (!pub || !priv) return json({ error: "notificações não configuradas" }, 500);
  webpush.setVapidDetails("mailto:contato@caiocalderaro.com.br", pub, priv);
  const { data: subs } = await admin.rpc("push_admins");
  let sent = 0;
  await Promise.all((subs ?? []).map(async (s: { endpoint: string; p256dh: string; auth: string }) => {
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, JSON.stringify({ title: d[0], body: d[1], url: d[2] }), { timeout: 10000 });
      sent++;
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) await admin.from("push_subscriptions").delete().eq("endpoint", s.endpoint);
    }
  }));
  return json({ sent, dia });
});
