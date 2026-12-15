"""Renderiza o painel como HTML estático (sem depender de JavaScript).
Semanas e detalhes dos produtos abrem com CSS puro (radio/checkbox), para funcionar mesmo
quando a área de membros bloqueia scripts dentro do iframe."""
import re
from html import escape as _e
from urllib.parse import quote

# Textos de cada painel: o Divisor (semanal) e o Divisor PRO (quinzenal, Pós-Formação).
VARIANTS = {
    'divisor': dict(
        eyb='Relatório Divisor nº {num} · Semana {date}',
        h1='{n} produtos validados para anunciar no Google esta semana',
        lead='Mercados EUA e Europa. Cada produto já vem com palavra-chave, CPA e STOP definidos. Escolha, afilie-se e suba a campanha.',
        sec='Produtos da semana', per='Semana', per_l='semana', per_pl='Semanas',
        logo='Divisor', pill='Relatório semanal', on_brand='#06210f'),
    'pro': dict(
        eyb='Divisor PRO nº {num} · Quinzena de {date}',
        h1='{n} produtos validados para anunciar no Google nesta quinzena',
        lead='Seleção exclusiva da Pós-Formação. Mercados EUA e Europa, com palavra-chave, CPA e STOP definidos em cada produto. Escolha, afilie-se e suba a campanha.',
        sec='Produtos da quinzena', per='Quinzena', per_l='quinzena', per_pl='Quinzenas',
        logo='Divisor<em class="pro">PRO</em>', pill='Relatório quinzenal · Pós-Formação', on_brand='#1a1206'),
}
V = VARIANTS['divisor']

MESES = ['jan', 'fev', 'mar', 'abr', 'mai', 'jun', 'jul', 'ago', 'set', 'out', 'nov', 'dez']

def esc(s): return _e('' if s is None else str(s), quote=True)

def _br(n, dec=0):
    s = f'{n:,.{dec}f}'
    return s.replace(',', 'X').replace('.', ',').replace('X', '.')

def fmt(n): return '—' if n is None else _br(n)
def usd(n): return '—' if n is None else 'US$ ' + _br(n, 2)

def label_date(d):
    dd, mm, yy = d.split('/'); return f'{int(dd)} {MESES[int(mm) - 1]} {yy}'

def trend(v):
    if not v or not v.get('values'): return 'flat', '—'
    a, b = v['values'][0], v['values'][-1]
    if a is None or b is None: return 'flat', '—'
    if not a: return ('up', '▲ novo') if b > 0 else ('flat', '—')
    p = (b - a) / a * 100
    if abs(p) < 5: return 'flat', '● estável'
    if p >= 300: return 'up', f'▲ {_br(b / a)}x'
    return ('up' if p > 0 else 'down'), ('▲ ' if p > 0 else '▼ ') + _br(abs(p)) + '%'

def last(v): return v['values'][-1] if v and v.get('values') else None

def cap(s): return s[:1].upper() + s[1:] if s else s

def reais(n): return '—' if n is None else 'R$ ' + _br(n)

def invest(p, rate=None):
    """Investimento para testar o produto = 1 comissão em reais (é o STOP). Usa o R$ do Word ou a cotação do relatório."""
    if p.get('commission_brl'): return p['commission_brl']
    if p.get('commission_usd') and rate: return p['commission_usd'] * rate
    return None

# faixas de investimento (1 comissão em R$); a primeira e a última pegam o que sobrar
BANDS = [(0, 100, 'Até R$ 100'), (100, 300, 'R$ 100 a R$ 300'), (300, 500, 'R$ 300 a R$ 500'),
         (500, 1000, 'R$ 500 a R$ 1.000'), (1000, float('inf'), 'Acima de R$ 1.000')]

def band_of(v):
    for k, (a, b, _) in enumerate(BANDS):
        if v < b: return k
    return len(BANDS) - 1

def comp_rows(p): return [(a, v) for a, v in (p.get('competition') or []) if a and v]

def comp_level(p):
    """Nível de concorrência para o cartão: pelo nº de anunciantes quando já medido; senão, o do Planejador do Google."""
    rows = comp_rows(p); src = None
    for a, v in rows:
        if 'anunciantes' in a.lower() and 'nível' in a.lower() and not re.search(r'aguard|medindo|em medi', v, re.I):
            src = (v, 'pelo nº de anunciantes'); break
    if not src:
        for a, v in rows:
            if 'planejador' in a.lower(): src = (v, 'Planejador do Google'); break
    if not src: return None
    v, origem = src
    m = re.match(r'\s*(baixa|média|media|alta)', v, re.I)
    if not m: return None
    lv = m.group(1).lower().replace('media', 'média')
    det = re.search(r'índice\s*\d+\s*/\s*100|\d+\s+anunciantes?', v, re.I)
    return {'lv': lv, 'cls': {'baixa': 'lv-low', 'média': 'lv-mid', 'alta': 'lv-high'}[lv],
            'det': (det.group(0) + ' · ' if det else '') + origem}

def comp_val(v):
    return 'em medição' if re.search(r'medindo|aguardando', v or '', re.I) else v

def chart(v, months):
    if not v or not v.get('values'): return ''
    mx = max([x or 0 for x in v['values']] + [1])
    bars = ''.join(f'<div class="bar"><b>{fmt(x)}</b><i style="height:{max(4, (x or 0) / mx * 80):.0f}%"></i><span>{esc(months[i] if i < len(months) else "")}</span></div>'
                   for i, x in enumerate(v['values']))
    return f'<div class="chart">{bars}</div>'

def copy_box(txt, label='Copiar'):
    return f'<div class="copy"><code>{esc(txt)}</code><button type="button" class="cbtn" data-copy="{esc(txt)}">{label}</button></div>'

def traffic_block(title, v, months):
    if not v: return ''
    c, t = trend(v)
    note = f'<div class="note">{esc(v.get("note"))}</div>' if v.get('note') else ''
    return f'<div><div class="subt">{title}<span class="tr {c}">{t}</span></div>{chart(v, v.get("months") or months)}{note}</div>'

def drawer(p, i, pid, rate=None):
    m = p.get('months') or []
    steps = [s.strip() for s in (p.get('aff_process') or '').split('+') if s.strip()]
    stop = p.get('stop') or ''
    sm = re.match(r'^(.*?)\s*(?:\((.*)\)|[—–-]\s*(.*))$', stop)
    stop_val = sm.group(1).strip() if sm else stop
    stop_why = (sm.group(2) or sm.group(3) or '').strip() if sm else ''
    kws = p.get('keywords') or []
    kw0 = kws[0]['term'] if kws else ''
    lock = ' <span class="lock">🔒 Exclusivo</span>' if p.get('hidden') else ''
    site_lbl = re.sub(r'/$', '', re.sub(r'^https?://', '', p.get('site') or ''))
    trends_chart = traffic_block('Interesse no Google Trends (0–100)', p.get('trends'), m)
    trends_img = (f'<div><div class="subt">{esc(p.get("trends_label") or "Google Trends (EUA)")}</div><img class="timg" src="{p["trends_img"]}" '
                  f'alt="Gráfico do Google Trends para {esc(p.get("name"))}"></div>') if p.get('trends_img') else ''
    trends_link = (f'<a class="btn ghost" href="https://trends.google.com/trends/explore?date=today%203-m&amp;geo=US&amp;q={quote(kw0)}" '
                   f'target="_blank" rel="noopener">Ver “{esc(kw0)}” no Google Trends (EUA, 90 dias) ↗</a>') if kw0 else ''
    resumo = (f"{p.get('name')}{(' (' + ptype(p)[0] + ')') if ptype(p) else ''}\nPlataforma: {p.get('platform')}\nComissão: {usd(p.get('commission_usd'))}\n"
              f"Palavra-chave: {', '.join('[' + k['term'] + '] (' + k['match'] + ')' for k in kws)}\n"
              f"{('Concorrência: ' + cap(comp_level(p)['lv']) + chr(10)) if comp_level(p) else ''}CPA: {p.get('cpa')}\nSTOP: {stop}\nAfiliação: {p.get('aff_process')} — {p.get('aff_link')}")
    cr, cl = comp_rows(p), comp_level(p)
    comp_blk = ''
    if cr:
        head = (f'<div class="compbar {cl["cls"]}"><span>⚔️ Concorrência</span><b>{esc(cap(cl["lv"]))}</b><em>{esc(cl["det"])}</em></div>' if cl else '')
        comp_blk = (f'<div class="blk"><h5><em>2</em>Concorrência</h5>{head}'
                    + ''.join(f'<div class="rowk"><span>{esc(a)}</span><b>{esc(comp_val(v))}</b></div>' for a, v in cr) + '</div>')
    n0 = 2 if cr else 1
    return f'''<div class="drawer" role="dialog" aria-label="{esc(p.get('name'))}">
  <div class="dh"><div class="rank">{i + 1}</div><div>{type_tag(p)}<h2>{esc(p.get('name'))}{lock}</h2><div class="plat">{esc(p.get('platform'))} · {esc(p.get('country') or '')} · {usd(p.get('commission_usd'))} por venda</div></div><label for="{pid}" class="x" aria-label="Fechar">✕</label></div>
  <div class="db">
    <div class="blk"><h5><em>1</em>Identificação</h5>
      {f'<div class="rowk"><span>Tipo</span><b>{esc(ptype(p)[0])}</b></div>' if ptype(p) else ''}
      <div class="rowk"><span>Plataforma</span><b>{esc(p.get('platform'))}</b></div>
      <div class="rowk"><span>Produto</span><b>{esc(p.get('name'))}</b></div>
      <div class="rowk"><span>País</span><b>{esc(p.get('country'))}</b></div>
      <div class="rowk"><span>Comissão</span><b style="color:var(--brand-ink)">{usd(p.get('commission_usd'))}{(' · ' + reais(invest(p, rate))) if invest(p, rate) else ''}</b></div>
      {f'<div class="rowk"><span>Investimento para testar</span><b>{reais(invest(p, rate))} <small class="muted">(1 comissão)</small></b></div>' if invest(p, rate) else ''}
      <div class="rowk"><span>Site do produtor</span><b><a href="{esc(p.get('site'))}" target="_blank" rel="noopener">{esc(site_lbl)} ↗</a></b></div>
    </div>
    {comp_blk}
    <div class="blk"><h5><em>{n0 + 1}</em>Tráfego · últimos 3 meses</h5><div class="tw">
      {traffic_block('Volume de buscas (palavra-chave)', p.get('searches'), m)}
      {traffic_block('Acessos ao site do produtor', p.get('visits'), m)}
      {trends_chart}{trends_img}{trends_link}
    </div></div>
    <div class="blk"><h5><em>{n0 + 2}</em>Palavra-chave</h5>
      {''.join(f'<div class="rowk"><span>Correspondência</span><b>{esc(k["match"])}</b></div>' + copy_box('[' + k['term'] + ']') for k in kws)}
    </div>
    <div class="blk"><h5><em>{n0 + 3}</em>Configuração da campanha</h5>
      <div class="rowk"><span>Estratégia de lance</span><b>CPA desejado</b></div>
      <div class="cpa"><b>{esc(p.get('cpa') or '—')}</b></div>
      {''.join(f'<div class="rowk"><span>{esc(k)}</span><b>{esc(v)}</b></div>' for k, v in (p.get('campaign_extra') or []))}
      <div class="stop"><span>⛔</span><div><b>STOP em {esc(stop_val)}</b><br>{esc(cap(stop_why))}</div></div>
    </div>
    <div class="blk"><h5><em>{n0 + 4}</em>Afiliação</h5>
      <div class="rowk"><span>Plataforma</span><b>{esc(p.get('aff_platform'))}</b></div>
      <div class="steps">{''.join(f'<div class="step"><i>{j + 1}</i>{esc(cap(s))}</div>' for j, s in enumerate(steps))}</div>
      <div class="all"><a class="btn" href="{esc(p.get('aff_link'))}" target="_blank" rel="noopener">Abrir site do produto ↗</a></div>
    </div>
    <button type="button" class="btn ghost cbtn" data-copy="{esc(resumo)}">Copiar resumo da campanha</button>
  </div>
</div>'''

def cat_info(c, k):
    """Nome, ícone e classe de cor de cada parte do relatório."""
    t = (c or '').lower()
    if 'nutra' in t: return 'Produtos Nutracêuticos', '💊', 'c-nutra'
    if 'commerce' in t or 'ecom' in t: return 'Produtos E-commerce', '🛒', 'c-ecom'
    if 'clickbank' in t: return 'Produtos ClickBank', '🏦', 'c-other'
    if re.search(r'\bcod\b', t): return 'Produtos COD', '📦', 'c-cod'
    return (c or 'Outros produtos'), '📦', 'c-other' if k else 'c-ecom'

def ptype(p):
    """Tipo do produto (Ecom, Nutra ou COD), pela parte do relatório. ClickBank aqui são suplementos: Nutra."""
    t = (p.get('category') or '').lower()
    if 'commerce' in t or 'ecom' in t: return 'Ecom', '🛒', 't-ecom'
    if 'nutra' in t or 'clickbank' in t: return 'Nutra', '💊', 't-nutra'
    if re.search(r'\bcod\b', t): return 'COD', '📦', 't-cod'
    return None

def type_tag(p):
    t = ptype(p)
    return f'<span class="ptype {t[2]}">{t[1]} {t[0]}</span>' if t else ''

def card(p, pid, rank, rate=None, sub=None):
    """Cartão do produto (um <label> que abre a gaveta do produto). Aparece nas duas visões, por tipo e por investimento."""
    sc, st = trend(p.get('searches')); vc, vt = trend(p.get('visits'))
    lock = ' <span class="lock">🔒 Exclusivo</span>' if p.get('hidden') else ''
    cl = comp_level(p); iv = invest(p, rate)
    comp = (f'<div class="compbar {cl["cls"]}"><span>⚔️ Concorrência</span><b>{esc(cap(cl["lv"]))}</b><em>{esc(cl["det"])}</em></div>'
            if cl else '')
    inv = f'<span class="inv">Investimento <b>{reais(iv)}</b></span>' if iv else ''
    return f'''<label for="{pid}" class="card">
  <div class="h"><div class="rank">{rank + 1}</div><div>{type_tag(p)}<h3>{esc(p.get('name'))}{lock}</h3><div class="plat">{esc(sub or p.get('platform'))} · {esc(p.get('country') or '')}</div></div>
    <div class="comm"><b>{usd(p.get('commission_usd'))}</b><span>comissão</span></div></div>
  {comp}
  <div class="metrics">
    <div class="m"><div class="l">Buscas / mês</div><div class="v"><b>{fmt(last(p.get('searches')))}</b><span class="tr {sc}">{st}</span></div></div>
    <div class="m"><div class="l">Acessos no site</div><div class="v"><b>{fmt(last(p.get('visits')))}</b><span class="tr {vc}">{vt}</span></div></div>
  </div>
  <div class="foot">{inv}<span class="tag">{esc(p.get('aff_process') or '')}</span><span class="go">Ver campanha →</span></div>
</label>'''

def week_section(r, w):
    P = r['products']; rate = r.get('usd_brl')
    top = sorted(P, key=lambda p: -(p.get('commission_usd') or 0))[0]
    def hot(p):  # acessos em alta; quando o Word não traz os 3 meses de acessos, vale a busca
        v = p.get('visits') or {}
        vals = v.get('values') or []
        return trend(v if len(vals) > 1 and vals[0] is not None and vals[-1] is not None else p.get('searches'))[0] == 'up'
    growing = sum(1 for p in P if hot(p))
    quick = sum(1 for p in P if re.fullmatch(r'1 clique', (p.get('aff_process') or '').strip(), re.I))
    plats = list(dict.fromkeys(x.strip() for p in P if p.get('platform') for x in re.split(r'[,/·]', p['platform']) if x.strip()))
    levels = [comp_level(p) for p in P]
    low = sum(1 for c in levels if c and c['lv'] == 'baixa')
    # o Word pode dividir os produtos em partes (ex.: E-commerce e Nutra); a numeração recomeça em cada parte
    cats = list(dict.fromkeys(p.get('category') for p in P))
    rank_of, cnt = [], {}
    for p in P:
        cnt[p.get('category')] = cnt.get(p.get('category'), 0) + 1; rank_of.append(cnt[p.get('category')] - 1)
    pids = [f'p{w}_{i}' for i in range(len(P))]
    # gavetas: uma por produto, fora das visões, para as duas visões abrirem a mesma
    drawers = ''.join(f'''<div class="pc"><input type="checkbox" class="tg" id="{pids[i]}" aria-label="Ver campanha de {esc(p.get('name'))}">
<label for="{pids[i]}" class="scrim" aria-hidden="true"></label>
{drawer(p, rank_of[i], pids[i], rate)}</div>''' for i, p in enumerate(P))
    hint = '<span>Toque em um produto para ver a campanha completa</span>'

    # ---- visão 1: por tipo de produto (partes do relatório) ----
    if len(cats) > 1 or cats[0]:
        # Divisão bem visível: atalhos grandes logo abaixo do topo + uma faixa colorida no começo de cada parte
        jumps, parts = [], []
        for k, c in enumerate(cats):
            idx = [i for i, p in enumerate(P) if p.get('category') == c]
            n = len(idx); lbl, ico, cls = cat_info(c, k)
            cid = f'cat{w}_{k}'
            ctop = max((P[i].get('commission_usd') or 0) for i in idx)
            jumps.append(f'<a class="catjump {cls}" href="#{cid}"><span class="ci">{ico}</span>'
                         f'<span class="ct"><small>Parte {k + 1}</small><b>{esc(lbl)}</b>'
                         f'<em>{n} produto{"s" if n != 1 else ""} · comissão até {usd(ctop)}</em></span><span class="ca">↓</span></a>')
            parts.append(f'<section class="catsec {cls}" id="{cid}"><div class="catbar"><span class="ci">{ico}</span>'
                         f'<div><small>Parte {k + 1} de {len(cats)}</small><h2>{esc(lbl)}</h2></div>'
                         f'<span class="cn">{n} produto{"s" if n != 1 else ""}</span></div>'
                         f'<div class="grid">{"".join(card(P[i], pids[i], rank_of[i], rate) for i in idx)}</div></section>')
        by_type = f'<nav class="catjumps" aria-label="Partes do relatório">{"".join(jumps)}</nav>' + ''.join(parts)
    else:
        by_type = f'<div class="grid">{"".join(card(p, pids[i], rank_of[i], rate) for i, p in enumerate(P))}</div>'

    # ---- visão 2: por valor de investimento (1 comissão em R$) ----
    inv = [invest(p, rate) for p in P]
    by_inv = ''
    if all(v is not None for v in inv):
        groups = {}
        for i, v in sorted(enumerate(inv), key=lambda t: t[1]): groups.setdefault(band_of(v), []).append(i)
        jumps, parts = [], []
        for k in sorted(groups):
            idx = groups[k]; n = len(idx); lbl = BANDS[k][2]; bid = f'band{w}_{k}'
            jumps.append(f'<a class="catjump c-band b{k}" href="#{bid}"><span class="ci">💰</span>'
                         f'<span class="ct"><small>Investimento</small><b>{esc(lbl)}</b>'
                         f'<em>{n} produto{"s" if n != 1 else ""}</em></span><span class="ca">↓</span></a>')
            parts.append(f'<section class="catsec c-band b{k}" id="{bid}"><div class="catbar"><span class="ci">💰</span>'
                         f'<div><small>Investimento para testar</small><h2>{esc(lbl)}</h2></div>'
                         f'<span class="cn">{n} produto{"s" if n != 1 else ""}</span></div>'
                         f'<div class="grid">{"".join(card(P[i], pids[i], j, rate) for j, i in enumerate(idx))}</div></section>')
        by_inv = (f'<p class="bandnote">O investimento para testar cada produto é <b>1 comissão</b> (o valor do STOP)'
                  f'{", com o dólar a " + reais(rate) if rate and not all(p.get("commission_brl") for p in P) else ""}. Escolha a faixa que cabe no seu bolso.</p>'
                  f'<nav class="catjumps" aria-label="Faixas de investimento">{"".join(jumps)}</nav>' + ''.join(parts))

    if by_inv:
        # duas visões, trocadas só com CSS (funciona mesmo se o iframe bloquear JavaScript)
        products_html = (f'<div class="sec-t"><h2>{V["sec"]}</h2>{hint}</div>'
                         f'<input type="radio" name="vw{w}" class="vr vr1" id="vt{w}" checked>'
                         f'<input type="radio" name="vw{w}" class="vr vr2" id="vi{w}">'
                         f'<div class="seg" role="group" aria-label="Organizar produtos"><span>Ver por</span>'
                         f'<label for="vt{w}" class="s1">🗂️ Tipo de produto</label><label for="vi{w}" class="s2">💰 Valor de investimento</label></div>'
                         f'<div class="vw vw1">{by_type}</div><div class="vw vw2">{by_inv}</div>')
    else:
        products_html = f'<div class="sec-t"><h2>{V["sec"]}</h2>{hint}</div>{by_type}'
    k3 = (f'<div class="kpi"><b>{low} de {len(P)}</b><span>Com concorrência baixa</span></div>' if any(levels)
          else f'<div class="kpi"><b>{quick}</b><span>Afiliação em 1 clique</span></div>')
    return f'''<section class="week week{w}">
  <section class="hero">
    <div class="eyb">{V['eyb'].format(num=r.get('num', ''), date=label_date(r['date']))}</div>
    <h1>{V['h1'].format(n=len(P))}</h1>
    <p>{V['lead']}</p>
    <div class="kpis">
      <div class="kpi"><b>{usd(top.get('commission_usd'))}</b><span>Maior comissão · {esc(top.get('name'))}</span></div>
      <div class="kpi"><b>{growing} de {len(P)}</b><span>Em alta (acessos ou buscas)</span></div>
      {k3}
      <div class="kpi"><b>{len(plats)}</b><span>{esc(' · '.join(plats))}</span></div>
    </div>
  </section>
  {products_html}
  {drawers}
  <p class="disc">Este relatório não garante resultados financeiros. Os resultados variam conforme a execução de cada aluno.</p>
</section>'''

LOGO = ('<svg viewBox="0 0 32 32"><rect x="12" y="2" width="8" height="28" rx="2" fill="var(--brand)"/>'
        '<rect x="2" y="12" width="28" height="8" rx="2" fill="var(--brand)"/><rect x="12" y="12" width="8" height="8" fill="var(--brand-ink)"/></svg>')

def render(reports, variant='divisor'):
    """Devolve (css_das_semanas, corpo_html)."""
    global V
    V = VARIANTS[variant]
    if not reports:
        return '', '<div class="wrap"><p style="padding:40px 0">Nenhum relatório ainda.</p></div>'
    radios = ''.join(f'<input type="radio" name="wk" class="wkr" id="w{w}"{" checked" if w == 0 else ""} aria-label="Relatório nº {r.get("num", "")}, {V["per_l"]} {label_date(r["date"])}">'
                     for w, r in enumerate(reports))
    new = '<span class="new">NOVO</span>'
    side = ''.join(f'<label for="w{w}" class="wk wk{w}"><span class="d"></span><span class="n">nº {r.get("num", "")}</span>{V["per"]} {label_date(r["date"])}{new if w == 0 else ""}</label>'
                   for w, r in enumerate(reports))
    chips = ''.join(f'<label for="w{w}" class="chip wk{w}">nº {r.get("num", "")} · {label_date(r["date"])}{" · novo" if w == 0 else ""}</label>'
                    for w, r in enumerate(reports))
    weeks = ''.join(week_section(r, w) for w, r in enumerate(reports))
    css = ''.join(f'#w{w}:checked~.layout .week{w}{{display:block}}'
                  f'#w{w}:checked~.layout .side .wk{w}{{background:var(--surface);color:var(--ink);box-shadow:var(--shadow)}}'
                  f'#w{w}:checked~.layout .side .wk{w} .d{{background:var(--brand)}}'
                  f'#w{w}:checked~.layout .chips .wk{w}{{background:var(--brand);border-color:var(--brand);color:{V["on_brand"]}}}'
                  f'#w{w}:focus-visible~.layout .wk{w}{{outline:2px solid var(--brand);outline-offset:2px}}\n'
                  for w in range(len(reports)))
    body = f'''{radios}
<header class="top"><div class="wrap">
  <div class="logo">{LOGO}{V['logo']}</div>
  <span class="pill"><i></i>{V['pill']}</span>
  <div class="sp"></div>
</div></header>
<div class="wrap layout">
  <aside class="side"><h4>Relatórios</h4><nav>{side}</nav></aside>
  <main><nav class="chips" aria-label="{V['per_pl']}">{chips}</nav>{weeks}</main>
</div>'''
    return css, body
