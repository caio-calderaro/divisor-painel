// Recebe os eventos do SES pelo SNS (entrega, bounce, reclamação de spam).
// URL cadastrada no SNS: .../functions/v1/ses-events?key=<SNS_SECRET>
import { db, env, json } from "../_shared/common.ts";

const TYPE: Record<string, string> = {
  Delivery: "delivery",
  Bounce: "bounce",
  Complaint: "complaint",
  Reject: "reject",
};

Deno.serve(async (req) => {
  const url = new URL(req.url);
  if (req.method !== "POST" || url.searchParams.get("key") !== env("SNS_SECRET")) {
    return json({ error: "não autorizado" }, 401);
  }

  const envelope = JSON.parse(await req.text());
  const topic = Deno.env.get("SNS_TOPIC_ARN");
  if (topic && envelope.TopicArn !== topic) return json({ error: "tópico errado" }, 403);

  // Primeira vez: o SNS pede para confirmar a assinatura.
  if (envelope.Type === "SubscriptionConfirmation") {
    const sub = new URL(envelope.SubscribeURL);
    if (!/^sns\.[a-z0-9-]+\.amazonaws\.com$/.test(sub.hostname)) return json({ error: "host inválido" }, 400);
    const r = await fetch(sub);
    return json({ confirmed: r.ok });
  }
  if (envelope.Type !== "Notification") return json({ ignored: envelope.Type });

  const msg = JSON.parse(envelope.Message);
  const kind = msg.eventType ?? msg.notificationType; // configuration set | notificação de identidade
  const type = TYPE[kind];
  const sesId = msg.mail?.messageId;
  if (!type || !sesId) return json({ ignored: kind });

  const permanent = type === "bounce" ? msg.bounce?.bounceType === "Permanent" : false;
  const detail =
    type === "bounce" ? { bounceType: msg.bounce?.bounceType, subType: msg.bounce?.bounceSubType,
                          diagnostic: msg.bounce?.bouncedRecipients?.[0]?.diagnosticCode }
    : type === "complaint" ? { feedbackType: msg.complaint?.complaintFeedbackType }
    : type === "reject" ? { reason: msg.reject?.reason }
    : null;

  const { error } = await db().rpc("ses_event", {
    p_ses_message_id: sesId, p_type: type, p_permanent: permanent, p_detail: detail,
  });
  if (error) return json({ error: error.message }, 500); // SNS tenta de novo
  return json({ ok: true });
});
