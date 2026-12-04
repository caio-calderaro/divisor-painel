import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2.45.4";

export function env(name: string): string {
  const v = Deno.env.get(name);
  if (!v) throw new Error(`variável de ambiente ${name} não configurada`);
  return v;
}

let _db: SupabaseClient | null = null;
export function db(): SupabaseClient {
  _db ??= createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), {
    auth: { persistSession: false },
  });
  return _db;
}

// ---------------------------------------------------------------- assinatura dos links
// Os links de abertura, clique e descadastro carregam uma assinatura HMAC, para que
// ninguém consiga descadastrar outra pessoa ou usar o redirecionador como open redirect.

const enc = new TextEncoder();
let _key: CryptoKey | null = null;
async function hmacKey(): Promise<CryptoKey> {
  _key ??= await crypto.subtle.importKey(
    "raw", enc.encode(env("LINK_SECRET")), { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  return _key;
}

function b64url(buf: ArrayBuffer): string {
  let s = "";
  for (const b of new Uint8Array(buf)) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export async function sign(...parts: string[]): Promise<string> {
  const mac = await crypto.subtle.sign("HMAC", await hmacKey(), enc.encode(parts.join("\n")));
  return b64url(mac).slice(0, 22);
}

export async function verify(sig: string | null, ...parts: string[]): Promise<boolean> {
  if (!sig) return false;
  const good = await sign(...parts);
  if (good.length !== sig.length) return false;
  let diff = 0;
  for (let i = 0; i < good.length; i++) diff |= good.charCodeAt(i) ^ sig.charCodeAt(i);
  return diff === 0;
}

export function json(body: unknown, status = 200, extra: HeadersInit = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", ...extra },
  });
}

/** Chamadas internas (pg_cron) mandam o header x-cron-secret. */
export function isCron(req: Request): boolean {
  const got = req.headers.get("x-cron-secret") ?? "";
  const want = Deno.env.get("CRON_SECRET") ?? "";
  return want.length > 0 && got === want;
}

export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
