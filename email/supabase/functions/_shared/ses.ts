import { AwsClient } from "npm:aws4fetch@1.0.20";
import { env } from "./common.ts";

let _aws: AwsClient | null = null;
function aws(): AwsClient {
  _aws ??= new AwsClient({
    accessKeyId: env("AWS_ACCESS_KEY_ID"),
    secretAccessKey: env("AWS_SECRET_ACCESS_KEY"),
    region: env("AWS_REGION"),
    service: "ses",
  });
  return _aws;
}

export interface OutgoingEmail {
  fromName: string;
  fromEmail: string;
  replyTo?: string | null;
  to: string;
  subject: string;
  html: string;
  text?: string | null;
  headers: Record<string, string>;
  tags: Record<string, string>;
}

export type SendResult =
  | { ok: true; messageId: string }
  | { ok: false; retry: boolean; error: string };

/** Nome com acento precisa ir codificado (RFC 2047). */
function encodeName(name: string): string {
  // deno-lint-ignore no-control-regex
  if (/^[\x20-\x7e]*$/.test(name)) return `"${name.replace(/(["\\])/g, "\\$1")}"`;
  const b = new TextEncoder().encode(name);
  let s = "";
  for (const x of b) s += String.fromCharCode(x);
  return `=?UTF-8?B?${btoa(s)}?=`;
}

export async function sendEmail(m: OutgoingEmail): Promise<SendResult> {
  const region = env("AWS_REGION");
  const body = {
    FromEmailAddress: `${encodeName(m.fromName)} <${m.fromEmail}>`,
    Destination: { ToAddresses: [m.to] },
    ReplyToAddresses: m.replyTo ? [m.replyTo] : undefined,
    ConfigurationSetName: Deno.env.get("SES_CONFIGURATION_SET") || undefined,
    EmailTags: Object.entries(m.tags).map(([Name, Value]) => ({ Name, Value })),
    Content: {
      Simple: {
        Subject: { Data: m.subject, Charset: "UTF-8" },
        Body: {
          Html: { Data: m.html, Charset: "UTF-8" },
          ...(m.text ? { Text: { Data: m.text, Charset: "UTF-8" } } : {}),
        },
        Headers: Object.entries(m.headers).map(([Name, Value]) => ({ Name, Value })),
      },
    },
  };

  let res: Response;
  try {
    res = await aws().fetch(`https://email.${region}.amazonaws.com/v2/email/outbound-emails`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  } catch (e) {
    return { ok: false, retry: true, error: `rede: ${e}` };
  }

  if (res.ok) {
    const data = await res.json();
    return { ok: true, messageId: data.MessageId };
  }
  const txt = await res.text();
  // 429 / Throttling / 5xx: tenta de novo depois. Resto (endereço inválido, rejeitado): falha.
  const retry = res.status === 429 || res.status >= 500 || /Throttl|TooManyRequests|LimitExceeded/i.test(txt);
  return { ok: false, retry, error: `${res.status} ${txt.slice(0, 500)}` };
}
