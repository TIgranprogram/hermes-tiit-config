"""Local TIIT draft builder. See README.md. Never writes to CRM."""
import argparse
import hashlib
import io
import json
import posixpath
import re
import unicodedata
from decimal import Decimal, ROUND_HALF_UP
from pathlib import Path
from urllib.parse import urlsplit
from xml.etree import ElementTree as ET
from zipfile import BadZipFile, ZipFile, ZipInfo, ZIP_DEFLATED
from PIL import Image

REL = '{http://schemas.openxmlformats.org/officeDocument/2006/relationships}'
EDIT = {'basePrice', 'markupPct', 'article', 'priceSource', 'priceUrl', 'review'}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def clean(text):
    return ' '.join(text.split())


def encoded(obj):
    return json.dumps(obj, ensure_ascii=False, allow_nan=False, indent=2).encode('utf-8')


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'Повтор ключа ' + key)
        result[key] = value
    return result


def sources(folder, ext):
    return sorted(f for f in folder.glob('*.' + ext) if not f.name.startswith('~$'))


def xml(z, path):
    raw = z.read(path)
    require(b'<!DOCTYPE' not in raw.upper(), 'DOCTYPE недопустим')
    return ET.fromstring(raw)


def checked(z):
    require(sum(f.file_size for f in z.infolist()) < 160_000_000, 'Документ слишком велик')
    require(len(set(z.namelist())) == len(z.namelist()), 'Дублирующиеся файлы в документе')


def relations(z, path):
    folder, file = posixpath.split(path)
    rel = posixpath.join(folder, '_rels', file + '.rels')
    if rel not in z.namelist():
        return {}
    return {r.get('Id'): (r.get('Target') if r.get('TargetMode') == 'External' else
                         posixpath.normpath(posixpath.join(folder, r.get('Target'))).lstrip('/'))
            for r in xml(z, rel)}


def picture(z, element, rels):
    pics = element.findall('.//{*}blip')
    require(len(pics) == 1, 'Нужна ровно одна встроенная фотография на строку')
    name = rels.get(pics[0].get(REL + 'embed'), '')
    require(name.startswith(('word/media/', 'xl/media/')), 'Нет локального изображения')
    return z.read(name)


def png(raw):
    with Image.open(io.BytesIO(raw)) as im:
        require(im.width * im.height <= 32_000_000, 'Изображение слишком велико')
        im = im.convert('RGBA')
        result = io.BytesIO()
        im.save(result, 'PNG', compress_level=7)
        return result.getvalue()


def cell(c):
    return '\n'.join(s for par in c.findall('{*}p')
                     if (s := clean(''.join(t.text or '' for t in par.findall('.//{*}t')))))


def quantity(s):
    m = re.fullmatch(r'(\d+(?:[,.]\d+)?)\s*(.*)', clean(s))
    require(m, 'Не распознано количество ' + s)
    units = {'': 'шт.', 'шт': 'шт.', 'комплект': 'компл.', 'компл': 'компл.',
             'погм': 'пог. м', 'погмм': 'пог. м', 'м': 'м', 'м2': 'м²', 'м²': 'м²'}
    suffix = re.sub(r'[.()\s]', '', m[2].lower())
    require(suffix in units, 'Не распознана единица ' + suffix)
    return float(m[1].replace(',', '.')), units[suffix]


def word(path):
    rows = []
    with ZipFile(path) as z:
        checked(z)
        doc = 'word/document.xml'
        rels = relations(z, doc)
        for table in xml(z, doc).findall('.//{*}tbl'):
            trs = table.findall('{*}tr')
            if not trs:
                continue
            head = [cell(c).lower() for c in trs[0].findall('{*}tc')]
            if len(head) != 6 or 'характеристик' not in head[2] or 'размер' not in head[3]:
                continue
            for tr in trs[1:]:
                cells = tr.findall('{*}tc')
                require(len(cells) == 6, 'Ожидалось шесть столбцов в ведомости')
                no, _, desc, size, count, note = map(cell, cells)
                require(no and desc, 'Пустой номер или характеристика')
                qty, unit = quantity(count)
                sig = no + '\n' + clean(desc) + '\n' + clean(size)
                key = 'maf-' + hashlib.sha256(sig.encode()).hexdigest()[:20]
                url = note if note.startswith(('https://', 'http://')) else ''
                row = dict(sourceKey=key, sourceNo=no, name=desc.splitlines()[0],
                           description=desc, unit=unit, quantity=qty, article='',
                           basePrice=None, markupPct=None, priceSource='', priceUrl=url,
                           review='' if url else note)
                rows.append((row, size, picture(z, cells[1], rels)))
    require(rows, 'Не найдена ведомость с характеристикой и размером')
    require(len({r['sourceKey'] for r, _, _ in rows}) == len(rows), 'Повтор идентичных строк ведомости')
    return rows


def excel(path, rows):
    with ZipFile(path) as z:
        checked(z)
        book = 'xl/workbook.xml'
        paths = relations(z, book)
        sheets = {s.get('name'): paths[s.get(REL + 'id')] for s in xml(z, book).findall('.//{*}sheet')}
        ss = [''.join(t.itertext()) for t in xml(z, 'xl/sharedStrings.xml')] if 'xl/sharedStrings.xml' in z.namelist() else []

        def cells(sheet):
            result = {}
            for c in sheet.findall('.//{*}c'):
                val = c.findtext('{*}v') or ''
                if c.get('t') == 's':
                    val = ss[int(val)]
                if c.get('t') == 'inlineStr':
                    val = ''.join(c.itertext())
                result[c.get('r')] = val.strip()
            return result

        sale = xml(z, sheets['КП'])
        calc = xml(z, sheets['Расчёт'])
        a, b = cells(sale), cells(calc)
        links = relations(z, sheets['Расчёт'])
        urls = {e.get('ref'): links.get(e.get(REL + 'id'), '') for e in calc.findall('.//{*}hyperlink')}
        dp = relations(z, sheets['КП'])[sale.find('{*}drawing').get(REL + 'id')]
        dr = relations(z, dp)
        pics = {}
        for e in xml(z, dp):
            if e.find('.//{*}pic') is None:
                continue
            n = int(e.findtext('{*}from/{*}row')) + 1
            require(n not in pics, 'Повтор изображения в строке ' + str(n))
            pics[n] = picture(z, e, dr)
        require(set(pics) == set(range(7, len(rows) + 7)), 'Строки фото не совпадают с ведомостью')
        require(sum(1 for k,v in b.items() if re.fullmatch(r'A\d+', k) and v.isdigit()) == len(rows),
                'Проверьте количество строк листа Расчёт')
        for i, (r, size, photo) in enumerate(rows, 7):
            n = str(i)
            require(a['A'+n] == b['A'+n] == str(i-6) and b['B'+n] == r['sourceNo']
                    and clean(b['J'+n]) == clean(r['description']) and a['E'+n] == r['unit']
                    and float(a['F'+n]) == r['quantity'], 'Расхождение DOCX и Excel в строке ' + n)
            price = float(b['E'+n]) if b.get('E'+n) else None
            pct = float(Decimal(b['F'+n]) * 100) if b.get('F'+n) else None
            review = b.get('I'+n, '')
            if price and pct is None:
                pct = 0
                review += ' Для сверки итога взято 0% из формулы с пустой наценкой. Подтвердить.'
            if a.get('D'+n):
                review += ' Код из таблицы требует сверки с реестром.'
            r.update(name=b['C'+n], priceUrl=urls.get('H'+n) or r['priceUrl'],
                     review=review.strip(), basePrice=price, markupPct=pct, priceSource=b.get('H'+n, ''))
            rows[i-7] = (r, size, photo)

def validate(row):
    for k in ('name','unit','description','article','priceSource','priceUrl','review'):
        require(isinstance(row[k],str), 'Неверный тип ' + k)
    require(row['name'].strip(), 'Нет наименования')
    url = row['priceUrl']
    if url:
        u = urlsplit(url)
        require(u.scheme in ('http','https') and u.hostname and not u.username and not u.password, 'Проверьте ссылку')
    for k in ('basePrice','quantity','markupPct'):
        v = row[k]
        if v is not None:
            require(type(v) in (float,int) and 0 <= v < 1e12, 'Некорректное число ' + k)
    require(row['quantity'] > 0, 'Нет количества')
    base, pct = row['basePrice'], row['markupPct']
    if base is None:
        require(pct is None, 'Наценка без цены')
        return None
    require(base > 0 and pct is not None and row['priceSource'].strip(), 'Укажите цену, источник и наценку')
    unit = (Decimal(str(base))*(1+Decimal(str(pct))/100)).quantize(Decimal('.01'), rounding=ROUND_HALF_UP)
    return (unit * Decimal(str(row['quantity']))).quantize(Decimal('.01'), rounding=ROUND_HALF_UP)


MB = 1024 * 1024


def source_documents(folder, selected, budget):
    require(len(selected) <= 10, 'Допускается до 10 оригиналов')
    names, files = set(), {}
    for arg in selected:
        path = folder / arg
        name = unicodedata.normalize('NFC', path.name)
        key = name.lower()
        require(key.endswith(('.docx', '.pdf')) and len(name.encode('utf-16-le')) <= 400
                and name == name.strip() and not name.startswith('.')
                and not re.search(r'[<>:"/\\|?*]', name)
                and not re.match(r'(?:con|prn|aux|nul|com\d|lpt\d)\.', key)
                and not any(unicodedata.category(c) in ('Cc', 'Cf') for c in name),
                f'Нужно корректное имя DOCX или PDF: {name}')
        require(key not in names, f'Повторяется имя оригинала: {name}')
        names.add(key)
        require(path.is_file() and path.stat().st_size <= budget, f'Недоступен или велик оригинал: {name}')
        raw = path.read_bytes()
        budget -= len(raw)
        require(budget >= 0, 'Пакет превышает 96 МБ до сжатия')
        if key.endswith('.pdf'):
            require(raw.startswith(b'%PDF-') and b'%%EOF' in raw[-1024:], f'Некорректный PDF: {name}')
        else:
            with ZipFile(io.BytesIO(raw)) as doc:
                entries = doc.infolist()
                sizes = {f.filename:f.file_size for f in entries}
                require(len(entries) <= 4096 and sum(f.file_size for f in entries) <= 256 * MB
                        and len({unicodedata.normalize('NFC', n).lower() for n in sizes}) == len(entries)
                        and sizes.get('[Content_Types].xml') and sizes.get('word/document.xml')
                        and all(f.compress_type in (0, ZIP_DEFLATED) and not f.flag_bits & ~0x080e
                                and not f.filename.lower().endswith('/vbaproject.bin') for f in entries),
                        f'Некорректный DOCX или макросы: {name}')
        files['documents/' + name] = raw
    return dict(sorted(files.items()))


def build(folder, project_key, title, revision, overrides=None, docx_only=False, include_source=()):
    require(re.fullmatch(r'[a-z0-9][a-z0-9_-]{0,62}', project_key) and revision >= 1 and title.strip(), 'Проверьте параметры проекта')
    docs = sources(folder, 'docx')
    books = [] if docx_only else sources(folder, 'xlsx')
    require(len(docs) == 1 and len(books) <= 1, 'Нужна одна ведомость и максимум один расчёт')
    rows = word(docs[0])
    if books:
        excel(books[0], rows)
    edits = {}
    if overrides:
        cfg = json.loads(overrides.read_text('utf-8-sig'), object_pairs_hook=unique)
        require(cfg['projectKey'] == project_key, 'Чужой проект')
        edits = cfg['lines']
        require(isinstance(edits,dict) and set(edits) <= {r['sourceKey'] for r,_,_ in rows}, 'Неизвестный ключ')
    lines, files, totals = [], {}, []
    for i, (row, size, photo) in enumerate(rows, 1):
        diff = edits.get(row['sourceKey'], {})
        require(isinstance(diff,dict) and set(diff) <= EDIT, 'Недопустимое поле')
        if 'basePrice' in diff:
            require({'markupPct','priceSource'} <= set(diff), 'При смене цены задайте наценку и источник')
        row.update(diff)
        if size:
            row['description'] += '\nРазмер: ' + size
        row['image'] = f'images/{i:03}.png'
        files[row['image']] = png(photo)
        cost = validate(row)
        if cost is not None:
            totals.append(cost)
        lines.append(row)
    data = dict(schema='tiit.offer.v1', projectKey=project_key, revision=revision, title=title, lines=lines)
    manifest = encoded(data)
    require(len(manifest) <= 2 * MB and 1 <= len(lines) <= 200, 'Лимит 200 строк и 2 МБ manifest.json')
    budget = 96 * MB - len(manifest) - sum(map(len, files.values()))
    require(budget >= 0, 'Пакет превышает 96 МБ до сжатия')
    files.update(source_documents(folder, include_source, budget))
    buf = io.BytesIO()
    with ZipFile(buf, 'w') as bundle:
        for name, raw in {'manifest.json':manifest, **files}.items():
            bundle.writestr(ZipInfo(name), raw, compress_type=ZIP_DEFLATED)
    require(buf.tell() <= 64 * MB, 'Пакет превышает 64 МБ после сжатия')
    with ZipFile(buf) as bundle:
        require(bundle.testzip() is None and json.loads(bundle.read('manifest.json')) == data, 'Ошибка ZIP')
    out = folder / 'Для Data Core'
    out.mkdir(exist_ok=True)
    prefix = out / (project_key + '-r' + str(revision))
    outputs = {prefix.with_suffix('.json'):manifest,prefix.with_suffix('.zip'):buf.getvalue()}
    for path, content in outputs.items():
        require(not path.exists() or path.read_bytes() == content, 'Изменённая версия требует новый --revision')
    for path, content in outputs.items():
        if not path.exists():
            with path.open('xb') as f:
                f.write(content)
    return dict(package=str(prefix.with_suffix('.zip')), count=len(lines), priced=len(totals),
                articles=sum(bool(x['article']) for x in lines), subtotal=str(sum(totals,Decimal('0.00'))))


if __name__ == '__main__':
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument('--folder', required=True, type=Path)
    args.add_argument('--project-key', required=True)
    args.add_argument('--title', required=True)
    args.add_argument('--revision', required=True, type=int)
    args.add_argument('--overrides', type=Path)
    args.add_argument('--include-source', type=Path, action='append', default=[],
                      help='Оригинал DOCX или PDF, путь от --folder либо абсолютный. Повторите для каждого файла.')
    args.add_argument('--docx-only', action='store_true')
    try:
        print(json.dumps(build(**vars(args.parse_args())),ensure_ascii=False))
    except (ValueError, KeyError, OSError, BadZipFile) as exc:
        args.error(str(exc))
