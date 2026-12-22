// Cria o acesso (e-mail + senha) sem depender de e-mail de confirmação,
// e troca a senha de quem esqueceu confirmando o CPF da compra.
// E-mail de admin só entra com o código de ativação (uso único).
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
const emailOk = (e: string) => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(e);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "método" }, 405);
  const body = await req.json().catch(() => ({}));
  const acao = String(body.acao ?? "criar");
  const email = String(body.email ?? "").trim().toLowerCase();
  const senha = String(body.password ?? "");
  const name = String(body.name ?? "").trim().slice(0, 60);
  if (!emailOk(email)) return json({ error: "Digite um e-mail válido." }, 400);
  if (senha.length < 6) return json({ error: "A senha precisa ter pelo menos 6 caracteres." }, 400);

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: adm, error: admErr } = await admin.from("admins").select("email, user_id").eq("email", email).maybeSingle();
  if (admErr) return json({ error: "Não deu certo agora. Tente de novo em instantes." }, 500);

  if (acao === "ativar_admin") {
    const recusa = json({ error: "Link de ativação inválido ou vencido." }, 400);
    if (!adm) return recusa;
    if (senha.length < 10) return json({ error: "Para o acesso de dono, use pelo menos 10 caracteres." }, 400);
    const { data: ok } = await admin.rpc("usar_ativacao", { p_email: email, p_codigo: String(body.codigo ?? "") });
    if (!ok) return recusa;
    if (adm.user_id) {
      const { error } = await admin.auth.admin.updateUserById(adm.user_id, { password: senha });
      return error ? json({ error: "Não deu para trocar a senha. Peça um link novo." }, 400) : json({ ok: true });
    }
    // Conta que já exista e não foi ativada por aqui pode ser de outra pessoa: não promove.
    const { data: u, error } = await admin.auth.admin.createUser({ email, password: senha, email_confirm: true, user_metadata: { name: name || email.split("@")[0] } });
    if (error || !u.user) return json({ error: "Não deu para criar a conta de dono. Peça um link novo." }, 400);
    const { error: e2 } = await admin.from("admins").update({ user_id: u.user.id }).eq("email", email);
    if (e2) { await admin.auth.admin.deleteUser(u.user.id); return json({ error: "Não deu para ativar. Peça um link novo." }, 500); }
    return json({ ok: true });
  }
  if (adm) return json({ error: "Esse e-mail é de administrador. Use o link de ativação." }, 400);

  if (acao === "criar") {
    const { error } = await admin.auth.admin.createUser({
      email, password: senha, email_confirm: true,
      user_metadata: { name: name || email.split("@")[0] },
    });
    if (error) {
      const msg = /already|registered|exists/i.test(error.message)
        ? "Esse e-mail já tem acesso. Entre com a sua senha."
        : "Não deu para criar agora. Tente de novo em instantes.";
      return json({ error: msg }, 400);
    }
    return json({ ok: true });
  }

  if (acao === "nova_senha") {
    const cpf = String(body.cpf ?? "").replace(/\D/g, "");
    if (cpf.length !== 11) return json({ error: "Digite o CPF da compra, com 11 números." }, 400);
    const { data: acc } = await admin.from("community_access").select("email").eq("email", email).eq("cpf", cpf).is("revoked_at", null).limit(1);
    if (!acc?.length) return json({ error: "Não achei compra com esse e-mail e esse CPF. Fale com o suporte." }, 400);
    const { data: prof } = await admin.from("profiles").select("id").eq("email", email).maybeSingle();
    if (!prof) return json({ error: "Esse e-mail ainda não tem acesso. Use Criar acesso." }, 400);
    const { error } = await admin.auth.admin.updateUserById(prof.id, { password: senha });
    if (error) return json({ error: "Não deu para trocar agora. Tente de novo." }, 400);
    await admin.from("profiles").update({ cpf }).eq("id", prof.id);
    return json({ ok: true });
  }

  return json({ error: "ação inválida" }, 400);
});
