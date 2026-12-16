import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from zipfile import ZipFile

sys.path.insert(0,str(Path(__file__).resolve().parents[2]/'tools'/'offer'))
import prepare


def fixture(p, names):
    def row(values):
        return '<tr>'+''.join('<tc><p><t>'+v+'</t></p></tc>' for v in values)+'</tr>'
    payload = row(['№','Вид','Характеристика','Размер','Количество','Ссылка'])
    for n in names:
        payload += row(['9','<blip r:embed="id1"/>',n,'200 мм','2',''])
    image = io.BytesIO()
    prepare.Image.new('RGB',(16,16)).save(image,'PNG')
    with ZipFile(p/'test.docx','w') as archive:
        archive.writestr('[Content_Types].xml','<Types/>')
        archive.writestr('word/document.xml',f'<tbl xmlns:r="{prepare.REL[1:-1]}"><tbl>{payload}</tbl></tbl>')
        archive.writestr('word/_rels/document.xml.rels','<rels><rel Id="id1" Target="media/file.png"/></rels>')
        archive.writestr('word/media/file.png',image.getvalue())


class Offer(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        fixture(self.root,['Товар А','Товар Б'])

    def build(self, revision=1, config=None):
        path = self.root/'config.json'
        if config is not None:
            path.write_text(json.dumps({'projectKey':'project','lines':config}),encoding='utf8')
        return prepare.build(self.root,'project','Тест',revision,path if config is not None else None,True)

    def test_documents(self):
        pdf = self.root/'ТЗ.pdf'
        pdf.write_bytes(b'%PDF-1.6\\n%%EOF')
        docs = [Path('test.docx'), pdf]
        def run(selected):
            return prepare.build(self.root,'project','Тест',1,docx_only=True,include_source=selected)
        result = run(docs)
        self.assertEqual(run(docs[::-1]),result)
        with ZipFile(result['package']) as bundle:
            for path in docs:
                self.assertEqual(bundle.read('documents/'+path.name),(self.root/path).read_bytes())
        with self.assertRaisesRegex(ValueError,'новый --revision'):
            run([])
        with self.assertRaisesRegex(ValueError,'Повторяется'):
            run([pdf,Path('тз.PDF')])
        with self.assertRaisesRegex(ValueError,'до 10'):
            run([pdf]*11)
        with self.assertRaisesRegex(ValueError,'имя'):
            run([Path('other.xlsx')])
        pdf.write_bytes(b'wrong')
        with self.assertRaisesRegex(ValueError,'Некорректный PDF'):
            run([pdf])
        with ZipFile(self.root/'test.docx','a') as archive:
            archive.writestr('word/vbaProject.bin', b'fake')
        with self.assertRaisesRegex(ValueError,'макросы'):
            run([docs[0]])

    def test_roundtrip(self):
        first = self.build()
        self.assertEqual(self.build(),first)
        with ZipFile(first['package']) as bundle:
            self.assertEqual(len(bundle.namelist()),3)
            rows = json.loads(bundle.read('manifest.json'))['lines']
        self.assertEqual([x['sourceNo'] for x in rows],['9','9'])
        self.assertIsNone(rows[0]['basePrice'])
        key = rows[0]['sourceKey']
        self.assertNotEqual(key,rows[1]['sourceKey'])
        update = {key:dict(basePrice=1.05,markupPct=10,priceSource='Прайс',article='ABC')}
        with self.assertRaises(ValueError):
            self.build(config=update)
        result = self.build(2,update)
        self.assertEqual(result['subtotal'],'2.32')
        self.assertEqual(result['articles'],1)
        fixture(self.root,['Товар Б','Товар А'])
        self.assertEqual(prepare.word(self.root/'test.docx')[1][0]['sourceKey'],key)

    def test_original_pixels(self):
        image = prepare.Image.new('RGB',(1499,137),(2,57,79))
        image.putpixel((1400,130),(2,9,38))
        buf = io.BytesIO()
        image.save(buf,'PNG')
        actual = prepare.Image.open(io.BytesIO(prepare.png(buf.getvalue())))
        self.assertEqual(actual.size,image.size)
        self.assertEqual(actual.convert('RGB').tobytes(),image.tobytes())

    def test_quantity_split_runs(self):
        c = prepare.ET.fromstring('<tc><p><r><t>3</t></r><r><t>3</t></r></p></tc>')
        self.assertEqual(prepare.quantity(prepare.cell(c)),(33,'шт.'))

    def test_bad_inputs(self):
        with self.assertRaises(ValueError):
            self.build(config={'unknown':{}})
        with self.assertRaises(ValueError):
            json.loads('{"a":1,"a":2}',object_pairs_hook=prepare.unique)
        fixture(self.root,['A','A'])
        with self.assertRaises(ValueError):
            self.build()
        with self.assertRaises(ValueError):
            prepare.quantity('3 бочки')
        self.assertEqual(prepare.quantity('100 пог.м.м'),(100,'пог. м'))
        self.assertEqual(prepare.quantity('1 (комплект)'),(1,'компл.'))


if __name__ == '__main__':
    unittest.main()
