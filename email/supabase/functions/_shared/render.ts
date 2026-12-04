import { env, sign } from "./common.ts";

export interface Recipient {
  messageId: string;
  email: string;
  firstName: string | null;
  lastName: string | null;
}

export interface CampaignContent {
  subject: string;
  preheader: string | null;
  html: string;
  textBody: string | null;
}

const escHtml = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

/** Links usados em cada mensagem. */
export async function linksFor(messageId: string) {
  const track = env("TRACK_BASE_URL").replace(/\/$/, "");
  const page = env("UNSUB_PAGE_URL");
  const s = await sign("u", messageId);
  const q = `m=${messageId}&s=${s}`;
  return {
    unsubscribePage: `${page}${page.includes("?") ? "&" : "?"}${q}`,
    unsubscribeOneClick: `${track}/u?${q}`,
    openPixel: `${track}/o?m=${messageId}&s=${await sign("o", messageId)}`,
    click: async (url: string) =>
      `${track}/c?m=${messageId}&u=${encodeURIComponent(url)}&s=${await sign("c", messageId, url)}`,
  };
}

/**
 * Personaliza e prepara o e-mail de um destinatário.
 * Aceita as mesmas variáveis do ActiveCampaign (%FIRSTNAME%, %LASTNAME%, %EMAIL%,
 * %UNSUBSCRIBELINK%) para os modelos antigos funcionarem sem mudança.
 */
export async function render(c: CampaignContent, r: Recipient, physicalAddress: string) {
  const L = await linksFor(r.messageId);
  const vars: Record<string, string> = {
    FIRSTNAME: r.firstName ?? "",
    LASTNAME: r.lastName ?? "",
    EMAIL: r.email,
    UNSUBSCRIBELINK: L.unsubscribePage,
  };
  const fill = (s: string, esc: (x: string) => string) =>
    s.replace(/%([A-Z]+)%/g, (all, k) => (k in vars ? (k === "UNSUBSCRIBELINK" ? vars[k] : esc(vars[k])) : all));

  const subject = fill(c.subject, (x) => x);
  let html = fill(c.html, escHtml);

  // Rastreia cliques: troca cada href http(s) pelo redirecionador (menos o de descadastro).
  const hrefs = [...html.matchAll(/href\s*=\s*(["'])(https?:\/\/[^"']+)\1/gi)];
  const done = new Map<string, string>();
  for (const m of hrefs) {
    const raw = m[2].replace(/&amp;/g, "&");
    if (raw === L.unsubscribePage || done.has(m[0])) continue;
    done.set(m[0], `href="${escHtml(await L.click(raw))}"`);
  }
  for (const [from, to] of done) html = html.split(from).join(to);

  // Pré-cabeçalho escondido (o texto que aparece ao lado do assunto na caixa de entrada).
  if (c.preheader) {
    const pre =
      `<div style="display:none;max-height:0;overflow:hidden;opacity:0;mso-hide:all">${escHtml(fill(c.preheader, (x) => x))}` +
      `${"&#847;&zwnj;&nbsp;".repeat(30)}</div>`;
    html = /<body[^>]*>/i.test(html) ? html.replace(/<body[^>]*>/i, (b) => b + pre) : pre + html;
  }

  // Rodapé obrigatório se o modelo não tiver o link de descadastro.
  if (!c.html.includes("%UNSUBSCRIBELINK%")) {
    const footer =
      `<div style="font:12px/1.5 Arial,sans-serif;color:#888;text-align:center;padding:24px 12px">` +
      (physicalAddress ? `${escHtml(physicalAddress)}<br>` : "") +
      `Não quer mais receber? <a href="${escHtml(L.unsubscribePage)}" style="color:#888">Descadastrar</a></div>`;
    html = /<\/body>/i.test(html) ? html.replace(/<\/body>/i, footer + "</body>") : html + footer;
  }

  // Pixel de abertura.
  const pixel = `<img src="${escHtml(L.openPixel)}" width="1" height="1" alt="" style="display:block;border:0;width:1px;height:1px">`;
  html = /<\/body>/i.test(html) ? html.replace(/<\/body>/i, pixel + "</body>") : html + pixel;

  const text = c.textBody
    ? fill(c.textBody, (x) => x) + (c.textBody.includes("%UNSUBSCRIBELINK%") ? "" : `\n\nDescadastrar: ${L.unsubscribePage}`)
    : null;

  return {
    subject,
    html,
    text,
    headers: {
      // Descadastro em 1 clique, exigido por Gmail e Yahoo para quem envia em volume.
      "List-Unsubscribe": `<${L.unsubscribeOneClick}>`,
      "List-Unsubscribe-Post": "List-Unsubscribe=One-Click",
    },
  };
}
