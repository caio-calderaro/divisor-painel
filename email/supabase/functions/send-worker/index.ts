// Worker de envio. O pg_cron chama a cada minuto; ele roda por até ~50 s,
// pega lotes da fila e envia pelo SES no ritmo de settings.max_per_second.
import { db, isCron, json, sleep } from "../_shared/common.ts";
import { render } from "../_shared/render.ts";
import { sendEmail } from "../_shared/ses.ts";

const RUN_MS = 50_000;

interface Campaign {
  id: number;
  subject: string;
  preheader: string | null;
  html: string;
  text_body: string | null;
  from_name: string;
  from_email: string;
  reply_to: string | null;
}

Deno.serve(async (req) => {
  if (!isCron(req)) return json({ error: "não autorizado" }, 401);
  const started = Date.now();
  const sb = db();

  await sb.rpc("enqueue_due_campaigns");

  const { data: s, error: se } = await sb.from("settings").select("*").eq("id", 1).single();
  if (se) return json({ error: se.message }, 500);
  if (s.paused) return json({ paused: true });

  const campaigns = new Map<number, Campaign>();
  let sent = 0, failed = 0, retried = 0;

  while (Date.now() - started < RUN_MS) {
    const { data: batch, error } = await sb.rpc("claim_messages", { p_limit: s.batch_size });
    if (error) return json({ error: error.message, sent, failed }, 500);
    if (!batch || batch.length === 0) break;

    // Dados dos contatos e das campanhas deste lote.
    const ids = [...new Set(batch.map((m: { contact_id: number }) => m.contact_id))];
    const { data: contacts } = await sb.from("contacts").select("id, first_name, last_name, status").in("id", ids);
    const byId = new Map((contacts ?? []).map((c) => [c.id, c]));
    const missing = [...new Set(batch.map((m: { campaign_id: number }) => m.campaign_id))].filter((id) => !campaigns.has(id as number));
    if (missing.length) {
      const { data } = await sb.from("campaigns")
        .select("id, subject, preheader, html, text_body, from_name, from_email, reply_to").in("id", missing);
      for (const c of data ?? []) campaigns.set(c.id, c);
      await sb.from("campaigns").update({ status: "sending" }).in("id", missing).eq("status", "queued");
    }

    // Envia em "rajadas" de max_per_second por segundo.
    for (let i = 0; i < batch.length; i += s.max_per_second) {
      const tick = Date.now();
      const slice = batch.slice(i, i + s.max_per_second);
      await Promise.all(slice.map(async (m: { id: string; campaign_id: number; contact_id: number; email: string }) => {
        const c = campaigns.get(m.campaign_id)!;
        const contact = byId.get(m.contact_id);
        // Pode ter descadastrado ou dado bounce depois de entrar na fila.
        if (!contact || contact.status !== "active") {
          await sb.from("messages").update({ status: "skipped", error: "contato não está ativo" }).eq("id", m.id);
          return;
        }
        const r = await render(
          { subject: c.subject, preheader: c.preheader, html: c.html, textBody: c.text_body },
          { messageId: m.id, email: m.email, firstName: contact.first_name, lastName: contact.last_name },
          s.physical_address,
        );
        const res = await sendEmail({
          fromName: c.from_name, fromEmail: c.from_email, replyTo: c.reply_to, to: m.email,
          subject: r.subject, html: r.html, text: r.text, headers: r.headers,
          tags: { message_id: m.id, campaign_id: String(m.campaign_id) },
        });
        if (res.ok) {
          sent++;
          await sb.from("messages")
            .update({ status: "sent", sent_at: new Date().toISOString(), ses_message_id: res.messageId, error: null })
            .eq("id", m.id);
        } else if (res.retry) {
          retried++;
          await sb.from("messages").update({ status: "queued", error: res.error }).eq("id", m.id);
        } else {
          failed++;
          await sb.from("messages").update({ status: "failed", error: res.error }).eq("id", m.id);
        }
      }));
      const wait = 1000 - (Date.now() - tick);
      if (wait > 0) await sleep(wait);
      if (Date.now() - started > RUN_MS) {
        // Sem tempo: devolve o resto do lote para a fila.
        const rest = batch.slice(i + s.max_per_second).map((m: { id: string }) => m.id);
        if (rest.length) await sb.from("messages").update({ status: "queued" }).in("id", rest);
        break;
      }
    }
    // Muitos erros temporários seguidos (limite do SES): para e tenta no próximo minuto.
    if (retried > s.max_per_second * 3) break;
  }

  await sb.rpc("finish_campaigns");
  return json({ sent, failed, retried, ms: Date.now() - started });
});
