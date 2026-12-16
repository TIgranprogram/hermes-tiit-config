"""Data Core C337. Без флагов только локальная сверка ZIP. Выпуск КП не поддерживается."""
import argparse
from functools import lru_cache
import hashlib
import io
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
from urllib.parse import urlencode
from zipfile import ZipFile

ROOT = '/api/offers/projects'
ROOT_FILE = Path(__file__).with_name('data-core-root.local.txt')
BASH = 'C:/Program Files/Git/bin/bash.exe'
MB = 1024 * 1024
PART_BYTES = 8 * MB
TEXT = ('sourceKey', 'sourceNo', 'name', 'unit', 'description', 'article', 'priceSource', 'priceUrl', 'review')
EDIT = ('sourceKey', 'name', 'description', 'unit', 'quantity', 'productId', 'basePrice',
        'markupPct', 'priceSource', 'priceUrl', 'review')


class Stop(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Stop(message)


def object_id(value):
    require(isinstance(value, str) and re.fullmatch('[a-f0-9]{24}', value), 'Неверный ID.')
    return value


def decode(raw):
    def unique(pairs):
        data = dict(pairs)
        require(len(data) == len(pairs), 'Повтор поля JSON.')
        return data

    data = json.loads(raw.decode('utf-8'), object_pairs_hook=unique)
    require(isinstance(data, dict) and 'statusCode' not in data and 'error' not in data,
            'API вернул ошибку или неизвестный ответ.')
    return data


@lru_cache(maxsize=1)
def crm_root():
    # Resolve once per CLI process, only when an API call is actually requested.
    value = os.environ.get('TIIT_DATA_CORE_ROOT', '').strip()
    if not value and ROOT_FILE.is_file():
        value = ROOT_FILE.read_text(encoding='utf-8-sig').strip()
    require(value and len(value.splitlines()) == 1 and Path(value).is_absolute(),
            'Укажите абсолютный путь в TIIT_DATA_CORE_ROOT или data-core-root.local.txt.')
    root = Path(value)
    require((root / 'deploy/synology/api.sh').is_file(), 'Нет deploy/synology/api.sh в каталоге Data Core.')
    return root


def request(method, route, body=None, binary=False):
    args = [BASH, 'deploy/synology/api.sh', 'prod', method, route]
    with tempfile.TemporaryDirectory() as temp:
        if body is not None:
            # Передаём снимок тех же байтов, для которых проверен SHA-256.
            if isinstance(body, bytes):
                path = (Path(temp) / 'offer.zip').absolute()
                # curl -F разбирает ',' и ';' как дополнительные файлы и атрибуты.
                # Пробелы сохраняет сам список argv. Кавычки в значении ломают Git Bash.
                require(not re.search(r'[,;"\x00-\x1f\x7f]', path.as_posix()),
                        'Недопустимый символ в пути временной папки для загрузки.')
                path.write_bytes(body)
                args.extend(['--form', 'file=@' + path.as_posix()])
            else:
                path = Path(temp) / 'edit.json'
                path.write_text(json.dumps(body, allow_nan=False), encoding='utf-8')
                args.append(path.as_posix())
        result = subprocess.run(args, cwd=crm_root(), capture_output=True, timeout=200,
                                env=dict(os.environ, MSYS2_ARG_CONV_EXCL='*'))
    require(result.returncode == 0, 'Ошибка соединения с Data Core.')
    return result.stdout if binary else decode(result.stdout)


def normal(row):
    fields = {}
    for key in TEXT:
        val = row.get(key)
        val = '' if val is None else val
        require(isinstance(val, str) and (key not in TEXT[:4] or val.strip()), 'Проверьте поле ' + key)
        fields[key] = val.strip()
    for key, low, high in [('quantity', .001, 10**6), ('basePrice', .01, 10**9), ('markupPct', -50, 200)]:
        val = row.get(key)
        if val in (None, '') and key != 'quantity':
            val = None if key == 'basePrice' else 0
        if key != 'basePrice' or val is not None:
            require(type(val) in (float, int) and low <= val <= high and
                    val == round(val, 3 if key == 'quantity' else 2), 'Проверьте число ' + key)
        fields[key] = val
    fields['image'] = bool(row.get('image'))
    return fields


def load(raw, count):
    require(len(raw) <= 64 * MB, 'Превышен размер ZIP.')
    with ZipFile(io.BytesIO(raw)) as archive:
        names = archive.namelist()
        require(len(names) == len(set(names)) and sum(z.file_size for z in archive.infolist()) <= 96 * MB
                and archive.getinfo('manifest.json').file_size <= 2 * MB, 'Проверьте состав ZIP.')
        data = decode(archive.read('manifest.json'))
        require(data['schema'] == 'tiit.offer.v1' and type(data['revision']) is int and data['revision'] > 0
                and data['projectKey'].strip() == data['projectKey'] and 0 < len(data['projectKey']) <= 128
                and data['title'].strip(), 'Проверьте реквизиты проекта.')
        lines = data['lines']
        require(isinstance(lines, list) and 1 <= len(lines) <= 200 and count in (None, len(lines)),
                'Не совпадает количество строк.')
        keys = set()
        for row in lines:
            key = normal(row)['sourceKey']
            require(key not in keys, 'Повтор sourceKey.')
            keys.add(key)
            image = row.get('image')
            if image:
                require(re.fullmatch(r'images/[A-Za-z0-9_-]{1,120}\.(png|jpe?g)', image, re.I)
                        and 0 < archive.getinfo(image).file_size <= 10 * MB, 'Проверьте фото.')
        require(archive.testzip() is None, 'Повреждён ZIP.')
    return data


def upload(raw, filename, digest):
    # prepare.py already includes documents inside the ZIP. Keep its exact bytes.
    if len(raw) <= 12 * MB:
        return request('POST', ROOT + '?createOnly=1', raw)
    require(0 < len(filename) <= 255 and filename.lower().endswith('.zip'), 'Проверьте имя архива.')
    token = secrets.token_hex(16)
    for index, offset in enumerate(range(0, len(raw), PART_BYTES)):
        part = raw[offset:offset+PART_BYTES]
        ack = request('POST', f'{ROOT}/parts/{token}/{index}', part)
        require(type(ack.get('index')) is int and ack['index'] == index and
                type(ack.get('size')) is int and ack['size'] == len(part),
                f'Сайт не подтвердил часть {index+1}. Сборка не запускалась.')
    files = [dict(name=filename, size=len(raw), sha256=digest)]
    return request('POST', ROOT + '/assemble?createOnly=1', dict(uploadId=token, files=files))


def lookup(data):
    response = request('GET', ROOT + '?' + urlencode({'projectKey': data['projectKey']}))
    items = response['items']
    require(isinstance(items, list) and response.get('total') == len(items) <= 1 and
            all(x['projectKey'] == data['projectKey'] for x in items), 'Поиск неоднозначен или есть дубли.')
    if not items:
        return None
    item = items[0]
    require(item['revision'] == data['revision'], 'На сайте уже есть другая ревизия. Запись запрещена.')
    return object_id(item['id'])


def verify(project, data, pid):
    require(project['id'] == pid and project['projectKey'] == data['projectKey'] and
            project['revision'] == data['revision'] and project['title'] == data['title'].strip() and
            type(project['version']) is int and project['version'] >= 1, 'Проект или версия не совпали.')
    require(len(project['lines']) == len(data['lines']), 'Количество строк на сайте отличается.')
    for i, (src, dst) in enumerate(zip(data['lines'], project['lines']), 1):
        a, b = normal(src), normal(dst)
        diff = [k for k in a if a[k] != b[k] or (k not in dst and k != 'image')]
        require(not diff, f'Строка {i}, расхождение полей ' + ', '.join(diff))


def set_company(project, company):
    require(project['version'] == 1 and project['customer'] == '' and project['companies'] == []
            and not project.get('issued'), 'Проект уже изменён. Фирма не назначена.')
    body = dict(version=1, customer='', companies=[dict(companyId=company, markupPct=0)],
                lines=[{k: row[k] for k in EDIT} for row in project['lines']])
    saved = request('PATCH', ROOT + '/' + project['id'], body)
    require(saved['id'] == project['id'] and saved['version'] == 2, 'Проверьте сохранение фирмы.')


def export(project, directory, company):
    pid, version = project['id'], project['version']
    base = ROOT + '/' + pid
    files = {}
    for preview in ([False, True] if company else [False]):
        query = dict(version=version)
        if preview:
            query['companyId'] = company
        label = 'preview-' + company if preview else 'internal'
        for kind, ext in [('excel', 'xlsx'), ('pdf', 'pdf')]:
            route = base + '/' + ('preview-' if preview else '') + kind + '?' + urlencode(query)
            content = request('GET', route, binary=True)
            if kind == 'excel':
                with ZipFile(io.BytesIO(content)) as book:
                    require({'xl/workbook.xml', '[Content_Types].xml'} <= set(book.namelist())
                            and book.testzip() is None, 'Неверный XLSX.')
            else:
                require(content.startswith(b'%PDF-') and b'%%EOF' in content[-1024:], 'Неверный PDF.')
            path = directory / f'{pid}-v{version}-{label}.{ext}'
            files[path] = content
    require(request('GET', base)['version'] == version, 'Версия изменилась во время выгрузки.')
    directory.mkdir(parents=True, exist_ok=True)
    require(not any(p.exists() for p in files), 'Файлы уже есть. Укажите новую папку.')
    for path, content in files.items():
        with path.open('xb') as out:
            out.write(content)
    return [str(p) for p in files]


def run(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('zip', type=Path)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--check', action='store_true', help='Сверить с сайтом без записи')
    modes.add_argument('--apply', action='store_true', help='Создать только отсутствующий проект')
    parser.add_argument('--project-key')
    parser.add_argument('--sha256')
    parser.add_argument('--expect-lines', type=int)
    parser.add_argument('--company-id', help='Фирма для образцов. При создании назначить с дополнительной наценкой 0%%.')
    parser.add_argument('--export-dir', type=Path)
    args = parser.parse_args(argv)
    with args.zip.open('rb') as file:
        raw = file.read(64 * MB + 1)
    data = load(raw, args.expect_lines)
    digest = hashlib.sha256(raw).hexdigest()
    result = dict(status='local', projectKey=data['projectKey'], sha256=digest, revision=data['revision'],
                  lines=len(data['lines']), zipBytes=len(raw),
                  uploadParts=(len(raw) + PART_BYTES - 1) // PART_BYTES if len(raw) > 12 * MB else 1)
    if args.project_key is not None or args.sha256 is not None or args.apply:
        require(args.project_key == data['projectKey'] and (args.sha256 or '').lower() == digest,
                'Для записи нужны точный --project-key и согласованный --sha256.')
    if not (args.check or args.apply):
        require(not args.export_dir and not args.company_id, 'Укажите --check или --apply.')
        return result

    company = object_id(args.company_id) if args.company_id is not None else None
    pid = lookup(data)
    if not pid and not args.apply:
        require(not args.export_dir, 'Проект отсутствует, выгрузка невозможна.')
        return dict(result, status='absent')
    new = pid is None
    if new:
        if company:
            firms = request('GET', '/api/offers/companies')['items']
            matches = [f for f in firms if f['id'] == company]
            require(len(matches) == 1 and matches[0]['hasBlank'] is True, 'Фирма или бланк недоступны.')
        created = upload(raw, args.zip.name, digest)
        require(created.get('created') is True and created.get('repeated') is False,
                'Сервер не подтвердил создание нового проекта.')
        pid = object_id(created['id'])
        require(lookup(data) == pid, 'После создания проект не найден по ключу.')
    path = ROOT + '/' + pid
    project = request('GET', path)
    verify(project, data, pid)
    require(hashlib.sha256(request('GET', path + '/original', binary=True)).hexdigest() == digest,
            'Контрольная сумма исходного ZIP на сайте отличается.')
    if new and company:
        verify(created, data, pid)
        set_company(project, company)
        saved = request('GET', path)
        verify(saved, data, pid)
        require(saved['version'] == 2 and saved['customer'] == '' and
                [r['productId'] for r in saved['lines']] == [r['productId'] for r in project['lines']]
                and [(x['companyId'], x['markupPct']) for x in saved['companies']] == [(company, 0)], 'Проверьте фирму и привязки.')
        project = saved
    if company:
        require(sum(f['companyId'] == company for f in project['companies']) == 1,
                'Фирма не выбрана. Существующий проект не меняем.')
    result.update(status='created' if new else 'matched', id=pid, version=project['version'],
                  issued=bool(project.get('issued')), reviewLines=sum(bool(x.get('issues')) for x in project['lines']))
    if args.export_dir:
        result['files'] = export(project, args.export_dir, company)
    return result


if __name__ == '__main__':
    try:
        print(json.dumps(run(), ensure_ascii=False))
    except Exception as error:  # Never echo HTTP payloads or subprocess arguments.
        print(str(error) if isinstance(error, Stop) else 'Ошибка файла, соединения или формата ответа.', file=sys.stderr)
        sys.exit('Остановлено. После попытки записи проверьте состояние через --check.')
