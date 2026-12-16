"""Offline-only checks for C337. Run python -B -X utf8 tests/offer/test_site.py."""
from copy import deepcopy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

spec = importlib.util.spec_from_file_location('offer_site', Path(__file__).resolve().parents[2] / 'tools/offer/site.py')
site = importlib.util.module_from_spec(spec)
spec.loader.exec_module(site)
PID, COMPANY = 'a' * 24, 'b' * 24
ROOT = '/api/offers/projects'
ITEM = ROOT + '/' + PID


def archive(files):
    stream = io.BytesIO()
    with ZipFile(stream, 'w') as bundle:
        for name, value in files.items():
            bundle.writestr(name, value)
    return stream.getvalue()


class SiteTest(unittest.TestCase):
    def setUp(self):
        # Even if the request mock is accidentally bypassed, never invoke bash.
        self.shell = self.enter_patch(site.subprocess, 'run')
        self.shell.side_effect = AssertionError('Network forbidden')
        self.api = self.enter_patch(site, 'request')
        self.api.side_effect = self.fake_site
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.path = self.folder / 'example.zip'
        self.rows = [dict(sourceKey=f's-{i}', sourceNo='22', name='Пример', description='Текст',
                          article='', priceSource='', priceUrl='', unit='шт.', quantity=i+1,
                          review='', markupPct=None if not i else 10, basePrice=100 if i else None,
                          image='images/001.png') for i in range(42)]
        data = dict(schema='tiit.offer.v1', projectKey='test-1', revision=1, title='Тест', lines=self.rows)
        self.raw = archive({'manifest.json': json.dumps(data), 'images/001.png': b'mock'})
        self.path.write_bytes(self.raw)
        self.check = [str(self.path), '--expect-lines', '42', '--check']
        self.apply = [str(self.path), '--apply', '--project-key', 'test-1', '--sha256',
                      hashlib.sha256(self.raw).hexdigest()]
        self.firm = ['--company-id', COMPANY]
        self.export = ['--export-dir', str(self.folder / 'files')]
        lines = [dict(x, image='image', markupPct=x['markupPct'] or 0, productId=None) for x in self.rows]
        self.project = dict(data, lines=lines, id=PID, version=1, companies=[], customer='')
        self.exists = False
        self.repeated = False
        self.original = self.raw

    def enter_patch(self, obj, key):
        p = patch.object(obj, key)
        self.addCleanup(p.stop)
        return p.start()

    def fake_site(self, method, route, body=None, binary=False):
        if route == ROOT + '?projectKey=test-1':
            self.assertEqual('GET', method)
            items = [self.project] if self.exists else []
            return dict(items=items, total=len(items))
        if route == '/api/offers/companies':
            return dict(items=[dict(id=COMPANY, hasBlank=True)])
        if method == 'POST':
            self.assertEqual(ROOT + '?createOnly=1', route)
            self.assertFalse(self.exists)
            self.assertEqual(body, self.raw)
            self.exists = True
            return dict(deepcopy(self.project), repeated=self.repeated, created=not self.repeated)
        if method == 'PATCH':
            self.assertEqual(route, ITEM)
            self.assertEqual(body['version'], 1)
            self.assertEqual(body['lines'], [{k: row[k] for k in site.EDIT} for row in self.project['lines']])
            self.assertEqual(body['companies'], [dict(companyId=COMPANY, markupPct=0)])
            self.project.update(version=2, companies=[dict(body['companies'][0], name='Первая')])
            return deepcopy(self.project)
        if route == ITEM:
            return deepcopy(self.project)
        self.assertTrue(binary)
        if route == ITEM + '/original':
            return self.original
        q = '?version=' + str(self.project['version'])
        preview = 'preview-' in route
        if preview:
            q += '&companyId=' + COMPANY
        prefix = ITEM + ('/preview-' if preview else '/')
        if route == prefix + 'excel' + q:
            return archive({'xl/workbook.xml': '', '[Content_Types].xml': ''})
        self.assertEqual(route, prefix + 'pdf' + q)
        return b'%PDF-1.6\n%%EOF'

    def writes(self):
        return [c.args[0] for c in self.api.call_args_list if c.args[0] != 'GET']

    def test_local_and_approval(self):
        self.assertEqual(site.run([str(self.path)])['lines'], 42)
        for args in (self.apply[:2], self.apply[:-1]+['0'*64], self.apply[:3]+['wrong']+self.apply[4:],
                     [str(self.path), '--expect-lines', '41']):
            with self.assertRaises(site.Stop):
                site.run(args)
        self.api.assert_not_called()

    def test_read_only(self):
        self.assertEqual(site.run(self.check)['status'], 'absent')
        self.exists = True
        self.assertEqual(site.run(self.check+self.export)['status'], 'matched')
        self.assertEqual(len(list((self.folder / 'files').iterdir())), 2)
        with self.assertRaises(site.Stop):
            site.run(self.check+self.export)
        self.assertFalse(self.writes())

    def test_new_company_preview_and_replay(self):
        result = site.run(self.apply+self.firm+self.export)
        self.assertEqual((result['status'], result['version'], len(result['files'])), ('created', 2, 4))
        self.assertEqual(site.run(self.apply+self.firm)['status'], 'matched')
        self.assertEqual(self.writes(), ['POST', 'PATCH'])

    def test_existing_never_patch(self):
        self.exists = True
        with self.assertRaises(site.Stop):
            site.run(self.apply+self.firm)
        self.project['version'] = 3
        self.project['lines'][30]['basePrice'] = 200
        with self.assertRaisesRegex(site.Stop, '31.*basePrice'):
            site.run(self.apply)
        self.assertFalse(self.writes())

    def test_changed_archive(self):
        self.original = b'changed'
        with self.assertRaises(site.Stop):
            site.run(self.apply+self.firm)
        self.assertEqual(self.writes(), ['POST'])

    def test_duplicate_revision(self):
        self.api.side_effect = None
        self.api.return_value = dict(items=[self.project, self.project], total=2)
        with self.assertRaises(site.Stop):
            site.run(self.apply)
        self.assertFalse(self.writes())

    def test_large_package(self):
        with ZipFile(self.path, 'a') as bundle:
            bundle.writestr('documents/example.pdf', b'%PDF-' + b'x'*(26*site.MB) + b'%%EOF')
        self.original = self.raw = self.path.read_bytes()
        self.apply[-1] = hashlib.sha256(self.raw).hexdigest()
        parts = []

        def accept(method, route, body=None, binary=False):
            if route.startswith(ROOT+'/parts/'):
                self.assertEqual(method, 'POST')
                key, number = route.split('/')[-2:]
                self.assertRegex(key, '^[0-9a-f]{32}$')
                self.assertEqual(int(number), len(parts))
                self.assertEqual(len(body), min(8*site.MB, len(self.raw) - len(parts)*8*site.MB))
                parts.append((key, body))
                return dict(index=int(number), size=len(body))
            if route == ROOT+'/assemble?createOnly=1':
                self.assertEqual(method, 'POST')
                self.assertEqual(len(parts), 4)
                self.assertEqual({key for key, _ in parts}, {body['uploadId']})
                self.assertEqual(b''.join(data for _, data in parts), self.raw)
                self.assertEqual(body['files'], [dict(name=self.path.name, size=len(self.raw), sha256=self.apply[-1])])
                self.exists = True
                return dict(self.project, created=True, repeated=False)
            return self.fake_site(method, route, body, binary)

        self.api.side_effect = accept
        result = site.run(self.apply+self.firm)
        self.assertEqual((result['status'], result['uploadParts']), ('created', 4))
        self.assertEqual(self.writes(), ['POST']*5+['PATCH'])

    def test_incomplete_upload(self):
        raw = bytes(12*site.MB+1)
        for ack in [dict(index=1, size=8*site.MB), dict(index=0, size=1)]:
            self.api.reset_mock()
            self.api.side_effect = [ack]
            with self.assertRaises(site.Stop):
                site.upload(raw, 'demo.zip', hashlib.sha256(raw).hexdigest())
            self.api.assert_called_once()
            self.assertIn('/parts/', self.api.call_args.args[1])

    def test_missing_created(self):
        self.api.side_effect = [dict(items=[], total=0), dict(self.project, repeated=False)]
        with self.assertRaises(site.Stop):
            site.run(self.apply)
        self.assertEqual(self.writes(), ['POST'])

    def test_race(self):
        self.repeated = True
        with self.assertRaises(site.Stop):
            site.run(self.apply+self.firm)
        self.assertEqual(self.writes(), ['POST'])

    def test_changed_before_patch(self):
        self.project.update(customer='Правка', version=2)
        with self.assertRaises(site.Stop):
            site.run(self.apply+self.firm)
        self.assertEqual(self.writes(), ['POST'])

    def test_timeout_no_retry(self):
        self.api.side_effect = [dict(items=[], total=0), TimeoutError()]
        with self.assertRaises(TimeoutError):
            site.run(self.apply)
        self.assertEqual(self.writes(), ['POST'])

    def test_order_and_empty_price(self):
        self.exists = True
        self.project['lines'][0]['basePrice'] = 15
        with self.assertRaisesRegex(site.Stop, 'basePrice'):
            site.run(self.apply)
        self.project['lines'].reverse()
        with self.assertRaisesRegex(site.Stop, 'sourceKey'):
            site.run(self.apply)
        self.assertFalse(self.writes())


class TransportTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='demo app ')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        stub = self.root / 'deploy/synology/api.sh'
        stub.parent.mkdir(parents=True)
        stub.write_text('exit 1', encoding='utf-8')
        self.config = self.root / 'example.local.txt'
        env = patch.dict(site.os.environ, {'TIIT_DATA_CORE_ROOT': str(self.root)})
        config = patch.object(site, 'ROOT_FILE', self.config)
        for p in (env, config):
            p.start()
            self.addCleanup(p.stop)
        site.crm_root.cache_clear()
        self.addCleanup(site.crm_root.cache_clear)

    def test_local_config(self):
        self.config.write_text('invalid', encoding='utf-8')
        self.assertEqual(site.crm_root(), self.root)
        site.crm_root.cache_clear()
        del site.os.environ['TIIT_DATA_CORE_ROOT']
        with self.assertRaises(site.Stop):
            site.crm_root()
        self.config.write_text(str(self.root) + '\n', encoding='utf-8-sig')
        self.assertEqual(site.crm_root(), self.root)

    @patch.object(site.subprocess, 'run')
    def test_empty_config(self, shell):
        del site.os.environ['TIIT_DATA_CORE_ROOT']
        with self.assertRaises(site.Stop):
            site.request('GET', ROOT)
        shell.assert_not_called()


    @patch.object(site.subprocess, 'run')
    def test_bad_form_path(self, shell):
        for char in (',', ';', '"', '\n'):
            with self.subTest(char=char), patch.object(site.tempfile, 'TemporaryDirectory') as tmp:
                tmp.return_value.__enter__.return_value = 'bad' + char + 'folder'
                with self.assertRaisesRegex(site.Stop, 'временной папки'):
                    site.request('POST', ROOT, b'zip')
        shell.assert_not_called()

    @unittest.skipUnless(Path(site.BASH).is_file(), 'Git Bash unavailable')
    def test_local_multipart_git_bash(self):
        from email import policy
        from email.parser import BytesParser
        from http.server import BaseHTTPRequestHandler, HTTPServer
        from threading import Thread

        received = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                content = self.rfile.read(int(self.headers['Content-Length']))
                raw = b'Content-Type: ' + self.headers['Content-Type'].encode() + b'\r\n\r\n' + content
                parts = BytesParser(policy=policy.default).parsebytes(raw).iter_parts()
                received.extend((p.get_param('name', header='content-disposition'), p.get_filename(),
                                 p.get_payload(decode=True)) for p in parts)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"ok":true}')

        # Only a synthetic API script in a temporary directory, no CRM or auth.
        with tempfile.TemporaryDirectory(prefix='offer test ') as folder, HTTPServer(('127.0.0.1', 0), Handler) as server:
            stub = Path(folder) / 'deploy/synology/api.sh'
            stub.parent.mkdir(parents=True)
            stub.write_bytes((
                'set -eu\ncd "$(dirname "$0")"\n'
                '[[ "$2" == POST && "$4" == --form && "$5" == *" "* && "$#" == 5 ]]\n'
                f'curl -q --noproxy "*" --max-time 10 -fsS -X POST http://127.0.0.1:{server.server_port}/ -F "$5"\n'
            ).encode())
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                payload = b'PK\x03\x04\x00\xff\r\n' + bytes(range(256))*1024
                with patch.dict(site.os.environ, {'TIIT_DATA_CORE_ROOT': folder}), patch.object(tempfile, 'tempdir', folder):
                    response = site.request('POST', ROOT + '/parts/' + 'a'*32 + '/0', payload)
                self.assertEqual(response, {'ok': True})
                self.assertEqual(received, [('file', 'offer.zip', payload)])
            finally:
                server.shutdown()
                thread.join()


    @patch.object(site.subprocess, 'run')
    def test_transport(self, shell):
        def fake(args, **opts):
            self.assertEqual(args[:3], [site.BASH, 'deploy/synology/api.sh', 'prod'])
            self.assertEqual(opts['cwd'], self.root)
            self.assertEqual(opts['env']['MSYS2_ARG_CONV_EXCL'], '*')
            self.assertTrue(opts['capture_output'])
            if args[4] == ROOT+'/assemble?createOnly=1':
                self.assertEqual(args[3], 'POST')
                self.assertEqual(json.loads(Path(args[5]).read_text('utf-8')), {'files': []})
            elif args[3] == 'POST':
                self.assertEqual(args[4:6], [ROOT+'?createOnly=1', '--form'])
                self.assertTrue(args[6].startswith('file=@'))
                self.assertNotIn('"', args[6])
                self.assertEqual(Path(args[6][6:]).read_bytes(), b'zip test')
            elif args[3] == 'PATCH':
                self.assertEqual(args[4], ITEM)
                self.assertEqual(json.loads(Path(args[5]).read_text('utf-8')), {'version': 1})
            else:
                self.assertEqual(args[3:], ['GET', ROOT+'?projectKey=demo'])
            return site.subprocess.CompletedProcess(args, 0, stdout=b'{"ok":true}')

        shell.side_effect = fake
        self.assertTrue(site.request('POST', ROOT+'?createOnly=1', b'zip test')['ok'])
        self.assertTrue(site.request('POST', ROOT+'/assemble?createOnly=1', {'files': []})['ok'])
        self.assertTrue(site.request('PATCH', ITEM, {'version': 1})['ok'])
        self.assertTrue(site.request('GET', ROOT+'?projectKey=demo')['ok'])

    @patch.object(site.subprocess, 'run')
    def test_http_failure(self, shell):
        shell.return_value = site.subprocess.CompletedProcess([], 0, stdout=b'{"statusCode":409,"message":"private"}')
        with self.assertRaises(site.Stop) as exc:
            site.request('POST', ROOT+'?createOnly=1', b'zip')
        self.assertNotIn('private', str(exc.exception))
        shell.assert_called_once()


if __name__ == '__main__':
    unittest.main()
