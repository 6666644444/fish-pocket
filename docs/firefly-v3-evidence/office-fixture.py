from io import BytesIO
from pathlib import Path
import sys
from zipfile import ZipFile
from xml.etree import ElementTree
from docx import Document
from openpyxl import Workbook, load_workbook
from PIL import Image
from pptx import Presentation
from pptx.util import Inches
from xlsxwriter import Workbook as SharedStringWorkbook

root = Path(sys.argv[1])
font = 'Microsoft YaHei'
text = '萤火虫文档验证'
image = BytesIO()
Image.new('RGB',(70,50),(15,100,180)).save(image,'PNG')
image.seek(0)
doc = Document()
run = doc.add_paragraph().add_run('draft'); run.font.name = font
row = doc.add_table(rows=1, cols=2).rows[0]; row.cells[0].text = 'A'; row.cells[1].text = 'B'
doc.add_picture(image, width=Inches(1)); doc.save(root/'draft.docx')
doc = Document(root/'draft.docx'); doc.paragraphs[0].runs[0].text = text; doc.save(root/'edited.docx')
doc = Document(root/'edited.docx'); assert doc.paragraphs[0].text == text and len(doc.inline_shapes) == 1 and doc.tables[0].cell(0,1).text == 'B'

book = Workbook(); sheet = book.active; sheet.title = '预算'; sheet['A1'] = text; sheet['A2'] = 5; sheet['A3'] = 7; sheet['A4'] = '=SUM(A2:A3)'; book.save(root/'draft.xlsx')
book = load_workbook(root/'draft.xlsx'); book['预算']['A3'] = 8; book.save(root/'edited.xlsx'); book.close()
book = load_workbook(root/'edited.xlsx'); assert book['预算']['A1'].value == text and book['预算']['A3'].value == 8 and book['预算']['A4'].value == '=SUM(A2:A3)'; book.close()

slides = Presentation(); slide = slides.slides.add_slide(slides.slide_layouts[6]);
shape = slide.shapes.add_textbox(Inches(1),Inches(1),Inches(4),Inches(1)); shape.text = 'draft'
image.seek(0); slide.shapes.add_picture(image, Inches(1), Inches(2)); slide.notes_slide.notes_text_frame.text = 'Speaker notes'; slides.save(root/'draft.pptx')
slides = Presentation(root/'draft.pptx'); run=slides.slides[0].shapes[0].text_frame.paragraphs[0].runs[0]; run.text=text; run.font.name=font; slides.save(root/'edited.pptx')
slides = Presentation(root/'edited.pptx'); assert slides.slides[0].shapes[0].text == text and len(slides.slides[0].shapes) == 2 and slides.slides[0].notes_slide.notes_text_frame.text == 'Speaker notes'

# A second producer writes shared strings, as typical Excel workbooks do.
with SharedStringWorkbook(root/'shared-text.xlsx') as shared:
    primary = shared.add_worksheet('Primary')
    primary.write('A1', text)
    primary.write_formula('A2', '=1+1', None, 99)
    shared.add_worksheet('Secondary').write('A1', text)

for extension in ('docx','xlsx','pptx'):
    with ZipFile(root/f'edited.{extension}') as file:
        assert file.testzip() is None
        for name in file.namelist():
            if name.endswith('.rels'):
                assert all(rel.get('TargetMode') != 'External' for rel in ElementTree.fromstring(file.read(name)))
        assert not any('vbaProject' in name for name in file.namelist())
    print(f'{extension}: write / reopen / edit / read-back / package relationships passed')
