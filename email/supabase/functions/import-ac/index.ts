// Importa listas, tags e contatos do ActiveCampaign, em pedaços.
// O pg_cron chama a cada minuto até tudo ficar "done" em import_state.
// Cada rodada dura ~100 s e respeita o limite da API do AC (5 chamadas/s).
import { db, env, isCron, json, sleep } from "../_shared/common.ts";

const RUN_MS = 100_000;
const PAGE = 100;

async function ac(path: string): Promise<any> {
  const base = env("AC_API_URL").replace(/\/$/, "");
  for (let attempt = 0; attempt < 5; attempt++) {
    const r = await fetch(`${base}/api/3/${path}`, { headers: { "Api-Token": env("AC_API_TOKEN") } });
    if (r.ok) return r.json();
    if (r.status === 429 || r.status >= 500) { await sleep(2000 * (attempt + 1)); continue; }
    throw new Error(`AC ${r.status} em ${path}: ${(await r.text()).slice(0, 300)}`);
  }
  throw new Error(`AC não respondeu em ${path}`);
}

const ts = (v: unknown) => {
  if (typeof v !== "string" || !v || v.startsWith("0000")) return null;
  const d = new Date(v);
  return isNaN(d.getTime()) ? null : d.toISOString();
};

type State = { step: string; cursor: string | null; done: boolean; rows: number };

Deno.serve(async (req) => {
  if (!isCron(req)) return json({ error: "não autorizado" }, 401);
  const sb = db();
  const started = Date.now();
  const time = () => Date.now() - started < RUN_MS;

  const { data: locked } = await sb.rpc("import_try_lock", { p_seconds: 150 });
  if (!locked) return json({ skipped: "outra importação rodando" });

  const log: Record<string, number> = {};
  try {
    const { data: rows } = await sb.from("import_state").select("*");
    const st = new Map<string, State>((rows ?? []).map((r: State) => [r.step, r]));
    const save = (s: State) =>
      sb.from("import_state").update({ cursor: s.cursor, done: s.done, rows: s.rows, updated_at: new Date().toISOString() })
        .eq("step", s.step);

    // 1) listas
    const lists = st.get("lists")!;
    while (!lists.done && time()) {
      const off = Number(lists.cursor ?? 0);
      const d = await ac(`lists?limit=${PAGE}&offset=${off}`);
      const items = (d.lists ?? []).map((l: any) => ({ ac_id: Number(l.id), name: `${l.name} [${l.id}]` }));
      if (items.length) await sb.from("lists").upsert(items, { onConflict: "ac_id" });
      lists.rows += items.length;
      lists.cursor = String(off + PAGE);
      lists.done = items.length < PAGE;
      await save(lists);
      await sleep(250);
    }

    // 2) tags (só as de contato)
    const tags = st.get("tags")!;
    while (lists.done && !tags.done && time()) {
      const off = Number(tags.cursor ?? 0);
      const d = await ac(`tags?limit=${PAGE}&offset=${off}`);
      const raw = d.tags ?? [];
      const items = raw.filter((t: any) => (t.tagType ?? "contact") === "contact")
        .map((t: any) => ({ ac_id: Number(t.id), name: `${t.tag} [${t.id}]` }));
      if (items.length) await sb.from("tags").upsert(items, { onConflict: "ac_id" });
      tags.rows += items.length;
      tags.cursor = String(off + PAGE);
      tags.done = raw.length < PAGE;
      await save(tags);
      await sleep(250);
    }

    // 3 e 4) membros de cada lista (ativos e descadastrados) e de cada tag
    for (const kind of ["list", "tag"] as const) {
      const s = st.get(kind === "list" ? "list_members" : "tag_members")!;
      if (!lists.done || !tags.done || s.done || !time()) continue;
      const { data: refs } = await sb.from(kind === "list" ? "lists" : "tags").select("ac_id").order("ac_id");
      const ids = (refs ?? []).map((r: { ac_id: number }) => r.ac_id);
      const statuses = kind === "list" ? [1, 2] : [0];
      let cur = s.cursor ? JSON.parse(s.cursor) : { i: 0, st: 0, after: 0 };

      while (!s.done && time()) {
        if (cur.i >= ids.length) { s.done = true; await save(s); break; }
        const refId = ids[cur.i];
        const status = statuses[cur.st];
        const filter = kind === "list" ? `listid=${refId}&status=${status}` : `tagid=${refId}`;
        const d = await ac(`contacts?${filter}&limit=${PAGE}&orders[id]=ASC&id_greater=${cur.after}`);
        const cs = d.contacts ?? [];
        if (cs.length) {
          const payload = cs.map((c: any) => ({
            ac_id: Number(c.id), email: c.email, first_name: c.firstName, last_name: c.lastName, phone: c.phone,
            last_open_at: ts(c.last_open_date), last_click_at: ts(c.last_click_date),
            bounced_hard: Number(c.bounced_hard ?? 0) > 0,
          }));
          const { data: n, error } = await sb.rpc("import_ac_page", {
            p_rows: payload, p_kind: kind, p_ref_ac_id: refId,
            p_list_status: status === 2 ? "unsubscribed" : "active",
          });
          if (error) throw new Error(error.message);
          s.rows += n ?? 0;
          log[kind] = (log[kind] ?? 0) + (n ?? 0);
        }
        if (cs.length < PAGE) {
          // terminou essa lista/status: vai para o próximo
          cur = cur.st + 1 < statuses.length ? { i: cur.i, st: cur.st + 1, after: 0 } : { i: cur.i + 1, st: 0, after: 0 };
        } else {
          cur.after = Math.max(...cs.map((c: any) => Number(c.id)));
        }
        s.cursor = JSON.stringify(cur);
        await save(s);
        await sleep(220);
      }
    }

    // 5) fechamento
    const fin = st.get("finalize")!;
    if (st.get("list_members")!.done && st.get("tag_members")!.done && !fin.done) {
      const { data: n } = await sb.rpc("import_finalize");
      fin.done = true;
      fin.rows = n ?? 0;
      await save(fin);
    }

    const { data: after } = await sb.from("import_state").select("step, done, rows").neq("step", "lock").order("step");
    return json({ imported_now: log, state: after, ms: Date.now() - started });
  } catch (e) {
    return json({ error: String(e), imported_now: log }, 500);
  } finally {
    await sb.rpc("import_unlock");
  }
});
