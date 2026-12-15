"""Converte um Relatório Divisor (.docx, ou .html exportado do Google Docs) em JSON estruturado."""
import docx, re, json, sys, os
from docx.table import Table
from docx.text.paragraph import Paragraph

def iter_blocks(d):
    for el in d.element.body.iterchildren():
        tag = el.tag.split('}')[1]
        if tag == 'p': yield Paragraph(el, d)
        elif tag == 'tbl': yield Table(el, d)

def rows(t):
    return [[c.text.strip() for c in _uniq(r.cells)] for r in t.rows]

def _uniq(cells):
    seen, res = set(), []
    for c in cells:
        if id(c._tc) in seen: continue
        seen.add(id(c._tc)); res.append(c)
    return res

def kv(t):
    d = {}
    for r in rows(t):
        if len(r) >= 2 and r[0] and r[1]: d[r[0]] = r[1]
    return d

def num(s):
    """Primeiro número do texto, no formato brasileiro ("1.096,39", "79 mil", "1,2 mi")."""
    m = re.search(r'-?\d[\d.]*(?:,\d+)?', s or '')
    if not m: return None
    try: v = float(m.group(0).replace('.', '').replace(',', '.'))
    except ValueError: return None
    tail = (s or '')[m.end():].strip().lower()
    if tail.startswith('mil'): v *= 1000
    elif re.match(r'mi\b|milh', tail): v *= 1000000
    return v

def brl(s):
    """Valor em reais dentro do texto, ex.: "US$ 55,00 (R$ 317,38)" -> 317.38."""
    m = re.search(r'R\$\s*([\d.]+(?:,\d+)?)', s or '')
    return num(m.group(1)) if m else None

def kvi(k, *names):
    """Busca numa tabela chave/valor sem diferenciar maiúsculas (o time alterna "Nome do Produto"/"Nome do produto")."""
    low = {a.lower(): v for a, v in k.items()}
    for n in names:
        if n.lower() in low: return low[n.lower()]
    return None

# títulos das seções de cada produto (em tabela com emoji ou em parágrafo "1. Identificação")
SECTIONS = (('IDENTIFICA', 'IDENTIFICA'), ('TRÁFEGO', 'traffic'), ('TRAFEGO', 'traffic'), ('PALAVRA', 'kw'),
            ('CAMPANHA', 'CAMPANHA'), ('AFILIA', 'AFILIA'), ('CONCORR', 'comp'),
            ('GOOGLE TRENDS', 'trends_img'), ('HISTÓRICO DE BUSCA', 'trends_img'), ('HISTORICO DE BUSCA', 'trends_img'))

def section_of(t):
    t = re.sub(r'^[^\wÀ-ÿ]*(\d+\.)?\s*', '', t).upper()
    if len(t) > 40: return None
    for key, sec in SECTIONS:
        if t.startswith(key): return sec
    return None

def _image(d, par):
    """Imagem embutida num parágrafo (ex.: gráfico do Google Trends) como data URI, já comprimida."""
    import base64, io
    for blip in par._p.iter('{http://schemas.openxmlformats.org/drawingml/2006/main}blip'):
        rid = blip.get('{http://schemas.openxmlformats.org/officeDocument/2006/relationships}embed')
        part = d.part.related_parts.get(rid)
        if part is None: continue
        data, mime = part.blob, part.content_type
        try:
            from PIL import Image
            im = Image.open(io.BytesIO(data)).convert('RGB')
            if im.width > 1100: im = im.resize((1100, round(im.height * 1100 / im.width)))
            buf = io.BytesIO(); im.save(buf, 'WEBP', quality=78); data, mime = buf.getvalue(), 'image/webp'
        except Exception: pass
        return f'data:{mime};base64,' + base64.b64encode(data).decode()
    return None

def parse(path):
    if path.lower().endswith(('.html', '.htm')):
        import subprocess, tempfile
        raw = open(path, 'rb').read()
        if not raw.lstrip().startswith(b'<'):
            import base64; raw = base64.b64decode(raw)
        tmp = tempfile.mkdtemp()
        h = os.path.join(tmp, 'in.html'); open(h, 'wb').write(raw)
        out = os.path.join(tmp, os.path.basename(path).rsplit('.', 1)[0] + '.docx')
        subprocess.run(['pandoc', h, '-o', out], check=True)
        r = parse(out)
        return r
    d = docx.Document(path)
    report = {"date": None, "products": []}
    fname = os.path.basename(path)
    m = re.search(r'(\d{2})(\d{2})(\d{4})', fname)
    cur = None
    category = None  # parte do relatório (E-commerce, Nutra...), quando o Word divide os produtos
    last_metric = None  # métrica de tráfego cuja observação vem no parágrafo seguinte
    pending = None  # formato novo: título da seção numa tabela e os dados na tabela seguinte
    for b in iter_blocks(d):
        if isinstance(b, Paragraph):
            if cur is not None and pending == 'trends_img':
                img = _image(d, b)
                if img: cur['trends_img'] = img; pending = None
            tx = b.text.strip()
            m2 = re.search(r'(\d{2}/\d{2}/\d{4})', tx)
            if m2 and not report["date"]: report["date"] = m2.group(1)
            mr = re.search(r'(?:D[óo]lar[^:]*:|US\$\s*1\s*=)\s*R\$\s*([\d.,]+)', tx, re.I)
            if mr and not report.get('usd_brl'): report['usd_brl'] = num(mr.group(1))
            # divisão do relatório em partes, ex.: "PARTE 1 — E-COMMERCE (10 produtos)"
            mp = re.fullmatch(r'PARTE\s+\d+\s*[—–:·.-]\s*(?:Produtos\s+)?(.+?)(?:\s*\(\d+\s*produtos?\))?', tx, re.I)
            if mp:
                category = mp.group(1).strip().lower().capitalize(); cur = None; pending = None
                continue
            if cur is not None:
                sec = section_of(tx)
                if sec and re.match(r'^\W*\d+\.\s', tx):
                    # formato de 11/12: o título da seção é um parágrafo ("2. Tráfego"), não uma tabela
                    pending = sec; last_metric = None; continue
                if tx and pending == 'AFILIA' and not re.match(r'^\d+\.\s', tx):
                    cur['aff_process'] = tx; continue
                if tx and last_metric is not None and not re.match(r'^\d+\.\s', tx):
                    # observação do gráfico logo abaixo da tabela
                    if not last_metric.get('note'): last_metric['note'] = tx
                    last_metric = None; continue
            m3 = re.fullmatch(r'-{2,}\s*(.+?)\s*-{2,}', tx)
            m4 = re.fullmatch(r'\d{1,2}\.\s+(.+?)', tx) if not m3 else None
            if m3 or m4:
                name = (m3 or m4).group(1)
                hidden = '🔒' in name or 'OCULTO' in name.upper()
                name = re.split(r'\s*🔒', name)[0].strip()
                cur = {"name": name}; report["products"].append(cur)
                if hidden: cur['hidden'] = True
                if category: cur['category'] = category
                pending = None
            continue
        if cur is None: continue
        r = rows(b); head = (r[0][0] if r and r[0] else '').upper()
        if len(r) == 1 and len(r[0]) == 1 and 'PRODUTO OCULTO' in head:
            # aviso "🔒 PRODUTO OCULTO — Afiliação somente via..." (não confundir com a seção AFILIAÇÃO)
            cur['hidden'] = True; continue
        if len(r) == 1 and len(r[0]) == 1:
            sec = section_of(r[0][0])
            if sec:
                pending = sec; last_metric = None
                if sec == 'trends_img' and 'HIST' in head: cur['trends_label'] = 'Histórico de buscas · 12 meses'
            elif 'PRODUTO OCULTO' in head: cur['hidden'] = True
            continue
        if 'GOOGLE TRENDS' in head and len(r) == 1:
            pending = 'trends_img'; continue
        if pending == 'traffic' and r and r[0] and re.match(r'volume|buscas|acessos|interesse', r[0][0].lower()):
            # uma tabela por métrica (rótulo + meses / "Volume" ou "Buscas" / "Observação: ...")
            lab = r[0][0].lower(); key = 'trends' if 'trends' in lab else 'searches' if 'busca' in lab else 'visits' if 'acesso' in lab else None
            vrow = next((x for x in r[1:] if x and x[0].strip().lower() == 'volume'), None) or \
                   next((x for x in r[1:] if x and x[0] and not x[0].lower().startswith('observa')), None)
            nrow = next((x for x in r[1:] if x and x[0].lower().startswith('observa')), None)
            if key and vrow:
                months = r[0][1:4]
                note = ''
                if nrow:  # "Observação: texto" na 1ª coluna, ou "Observações | texto"
                    note = nrow[1] if len(nrow) > 1 and nrow[1] else re.sub(r'^observa[çc][õoãa]+e?s?:?\s*', '', nrow[0], flags=re.I)
                cur[key] = {"values": [num(v) for v in vrow[1:4]], "note": note, "months": months}
                cur.setdefault('months', months); last_metric = cur[key]
            continue  # a próxima tabela pode ser a outra métrica
        if pending == 'traffic' and head.startswith('MÉTRICA'): head = 'TRÁFEGO'
        elif pending == 'kw' and head.startswith('PALAVRA'): head = 'PALAVRA'
        elif pending in ('IDENTIFICA', 'CAMPANHA', 'AFILIA'): head = pending
        elif pending == 'comp': head = 'CONCORR'
        pending = None
        if 'PRODUTO OCULTO' in head:
            cur['hidden'] = True
        elif 'IDENTIFICA' in head:
            k = kv(b)
            com = kvi(k, 'Comissão')
            cur.update(platform=kvi(k, 'Plataforma'), name=kvi(k, 'Nome do Produto') or cur['name'],
                       site=kvi(k, 'Site Produtor'), country=kvi(k, 'País'),
                       commission_usd=num(com), commission_brl=brl(com), commission_raw=com)
            if k.get('Afiliação'): cur.setdefault('aff_process', k.get('Afiliação'))
        elif 'TRÁFEGO' in head or 'TRAFEGO' in head:
            hdr = next((x for x in r if x and x[0].lower().startswith('métrica')), None)
            months = hdr[1:4] if hdr else ['M1','M2','M3']
            cur['months'] = months
            for x in r:
                if len(x) < 5: continue
                lab = x[0].lower(); key = 'trends' if 'trends' in lab else 'searches' if 'busca' in lab else 'visits' if 'acesso' in lab else None
                if key: cur[key] = {"values": [num(v) for v in x[1:4]], "note": x[4], "months": months}
        elif 'PALAVRA' in head:
            k = kv(b)
            if k.get('Palavra-chave') and k.get('Palavra-chave') not in ('Tipo de Correspondência', 'Correspondência'):
                # formato chave/valor: "Palavra-chave | termo" e "Tipo de Correspondência | EXATA"
                cur['keywords'] = [{"term": k['Palavra-chave'], "match": kvi(k, 'Tipo de Correspondência', 'Correspondência') or ''}]
            else:
                # formato lista: cabeçalho "Palavra-chave | Tipo de Correspondência" e uma linha por termo
                kws = [x for x in r if len(x) >= 2 and x[0] and 'PALAVRA' not in x[0].upper() and 'TIPO DE CORRESP' not in x[1].upper()]
                cur['keywords'] = [{"term": x[0], "match": x[1]} for x in kws]
        elif 'CAMPANHA' in head:
            k = kv(b); cur['cpa'] = kvi(k, 'Estratégia CPA'); cur['stop'] = kvi(k, 'STOP')
            cur['campaign_extra'] = [[a, v] for a, v in k.items() if a not in ('Estratégia CPA', 'STOP') and 'CAMPANHA' not in a.upper()]
        elif 'CONCORR' in head:
            # campo "Concorrência": anunciantes EUA/Europa (espião de leilão) e nível no Planejador do Google
            cur['competition'] = [[a, v] for a, v in kv(b).items() if 'CONCORR' not in a.upper()]
        elif 'AFILIA' in head:
            k = kv(b); cur['aff_platform'] = k.get('Plataforma'); cur['aff_process'] = k.get('Processo') or cur.get('aff_process')
            cur['aff_link'] = k.get('Link do Site')
    if not report['date'] and m: report['date'] = f"{m.group(1)}/{m.group(2)}/{m.group(3)}"
    return report

if __name__ == '__main__':
    print(json.dumps(parse(sys.argv[1]), ensure_ascii=False, indent=1))
