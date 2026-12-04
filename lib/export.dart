import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:printing/printing.dart';

import 'download_stub.dart' if (dart.library.html) 'download_web.dart';
import 'widgets.dart';

// =====================================================================
//  Saving documents as PDF, PNG or Excel (.xlsx), plus print / share.
//  No extra packages: Excel files are written by hand (they are zipped XML).
// =====================================================================

/// One spreadsheet cell value: String, int, double or null.
typedef XlsxRow = List<Object?>;

/// Builds a one-sheet .xlsx file. The first [headerRows] rows are bold.
/// Columns in [textColumns] are stored as text (keeps barcodes like 0123… exactly),
/// doubles are shown with 2 decimals, and [widths] sets column widths (characters).
/// [images] puts a picture (JPEG or PNG bytes) in column A of those rows (row index → bytes);
/// rows with a picture are made taller.
Uint8List buildXlsx(
  List<XlsxRow> rows, {
  String sheetName = 'Sheet1',
  int headerRows = 1,
  Set<int> textColumns = const {},
  List<double>? widths,
  Map<int, Uint8List> images = const {},
}) {
  String esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '');

  String colName(int i) {
    var n = i + 1;
    var s = '';
    while (n > 0) {
      final m = (n - 1) % 26;
      s = String.fromCharCode(65 + m) + s;
      n = (n - 1) ~/ 26;
    }
    return s;
  }

  // Styles (cellXfs): 0 normal, 1 bold, 2 money 0.00, 3 text, 4 whole number.
  final sheet = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write('<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">');
  if (rows.isNotEmpty && headerRows > 0) {
    sheet.write('<sheetViews><sheetView workbookViewId="0">'
        '<pane ySplit="$headerRows" topLeftCell="A${headerRows + 1}" activePane="bottomLeft" state="frozen"/>'
        '</sheetView></sheetViews>');
  }
  if (widths != null && widths.isNotEmpty) {
    sheet.write('<cols>');
    for (var i = 0; i < widths.length; i++) {
      sheet.write('<col min="${i + 1}" max="${i + 1}" width="${widths[i]}" customWidth="1"/>');
    }
    sheet.write('</cols>');
  }
  sheet.write('<sheetData>');
  for (var r = 0; r < rows.length; r++) {
    final row = rows[r];
    final header = r < headerRows;
    sheet.write(images.containsKey(r) ? '<row r="${r + 1}" ht="48" customHeight="1">' : '<row r="${r + 1}">');
    for (var c = 0; c < row.length; c++) {
      final v = row[c];
      if (v == null) continue;
      final ref = '${colName(c)}${r + 1}';
      if (!header && v is num && !textColumns.contains(c)) {
        final style = v is int ? 4 : 2;
        sheet.write('<c r="$ref" s="$style"><v>$v</v></c>');
      } else {
        final style = header ? 1 : (textColumns.contains(c) ? 3 : 0);
        sheet.write('<c r="$ref" t="inlineStr" s="$style"><is><t xml:space="preserve">${esc('$v')}</t></is></c>');
      }
    }
    sheet.write('</row>');
  }
  sheet.write('</sheetData>');
  if (rows.isNotEmpty && headerRows > 0) {
    final lastCol = colName(rows.fold<int>(1, (m, r) => r.length > m ? r.length : m) - 1);
    sheet.write('<autoFilter ref="A$headerRows:$lastCol${rows.length}"/>');
  }
  if (images.isNotEmpty) sheet.write('<drawing r:id="rId1"/>');
  sheet.write('</worksheet>');

  final safeSheet = esc(sheetName.replaceAll(RegExp(r'[\\/?*\[\]:]'), ' ')).trim();
  final files = <String, String>{
    '[Content_Types].xml': '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
        '${images.isEmpty ? '' : '<Default Extension="jpeg" ContentType="image/jpeg"/><Default Extension="png" ContentType="image/png"/>'
            '<Override PartName="/xl/drawings/drawing1.xml" ContentType="application/vnd.openxmlformats-officedocument.drawing+xml"/>'}'
        '</Types>',
    '_rels/.rels': '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>',
    'xl/workbook.xml': '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        '<sheets><sheet name="${safeSheet.isEmpty ? 'Sheet1' : (safeSheet.length > 31 ? safeSheet.substring(0, 31) : safeSheet)}" sheetId="1" r:id="rId1"/></sheets>'
        '</workbook>',
    'xl/_rels/workbook.xml.rels': '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
        '</Relationships>',
    'xl/styles.xml': '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        '<numFmts count="1"><numFmt numFmtId="164" formatCode="#,##0.00"/></numFmts>'
        '<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font>'
        '<font><b/><sz val="11"/><name val="Calibri"/></font></fonts>'
        '<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>'
        '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
        '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
        '<cellXfs count="5">'
        '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
        '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
        '<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
        '<xf numFmtId="49" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
        '<xf numFmtId="1" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
        '</cellXfs>'
        '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>'
        '</styleSheet>',
    'xl/worksheets/sheet1.xml': sheet.toString(),
  };

  final archive = Archive();
  if (images.isNotEmpty) {
    // Pictures: xl/media/imageN.*, placed by xl/drawings/drawing1.xml (one per row, column A).
    final drawing = StringBuffer()
      ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..write('<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" '
          'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
          'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">');
    final rels = StringBuffer()
      ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..write('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">');
    var n = 0;
    final keys = images.keys.toList()..sort();
    for (final r in keys) {
      final img = images[r]!;
      n++;
      final png = img.length > 8 && img[0] == 0x89 && img[1] == 0x50;
      final ext = png ? 'png' : 'jpeg';
      final media = 'xl/media/image$n.$ext';
      archive.addFile(ArchiveFile(media, img.length, img));
      rels.write('<Relationship Id="rId$n" '
          'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" '
          'Target="../media/image$n.$ext"/>');
      // Fit in 56 x 56 px, keeping the shape.
      final size = imageSize(img);
      var w = 56.0, h = 56.0;
      if (size != null && size.$1 > 0 && size.$2 > 0) {
        final scale = 56 / (size.$1 > size.$2 ? size.$1 : size.$2);
        w = size.$1 * scale;
        h = size.$2 * scale;
      }
      final cx = (w * 9525).round(), cy = (h * 9525).round();
      drawing.write('<xdr:oneCellAnchor><xdr:from><xdr:col>0</xdr:col><xdr:colOff>38100</xdr:colOff>'
          '<xdr:row>$r</xdr:row><xdr:rowOff>38100</xdr:rowOff></xdr:from><xdr:ext cx="$cx" cy="$cy"/>'
          '<xdr:pic><xdr:nvPicPr><xdr:cNvPr id="${n + 1}" name="Picture $n"/>'
          '<xdr:cNvPicPr><a:picLocks noChangeAspect="1"/></xdr:cNvPicPr></xdr:nvPicPr>'
          '<xdr:blipFill><a:blip r:embed="rId$n"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill>'
          '<xdr:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="$cx" cy="$cy"/></a:xfrm>'
          '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:pic><xdr:clientData/></xdr:oneCellAnchor>');
    }
    drawing.write('</xdr:wsDr>');
    rels.write('</Relationships>');
    files['xl/drawings/drawing1.xml'] = drawing.toString();
    files['xl/drawings/_rels/drawing1.xml.rels'] = rels.toString();
    files['xl/worksheets/_rels/sheet1.xml.rels'] = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing" '
        'Target="../drawings/drawing1.xml"/></Relationships>';
  }
  files.forEach((name, text) {
    final bytes = utf8.encode(text);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  final List<int>? zipped = ZipEncoder().encode(archive);
  return Uint8List.fromList(zipped ?? const <int>[]);
}

/// Width and height of a JPEG or PNG, or null if unknown.
(int, int)? imageSize(Uint8List b) {
  if (b.length > 24 && b[0] == 0x89 && b[1] == 0x50) {
    int be(int i) => (b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3];
    return (be(16), be(20));
  }
  if (b.length > 4 && b[0] == 0xFF && b[1] == 0xD8) {
    var i = 2;
    while (i + 9 < b.length) {
      if (b[i] != 0xFF) {
        i++;
        continue;
      }
      final marker = b[i + 1];
      if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
        i += 2;
        continue;
      }
      final len = (b[i + 2] << 8) | b[i + 3];
      final isSof = marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC;
      if (isSof) {
        final h = (b[i + 5] << 8) | b[i + 6];
        final w = (b[i + 7] << 8) | b[i + 8];
        return (w, h);
      }
      i += 2 + len;
    }
  }
  return null;
}

/// Each PDF page as a PNG image (150 dpi).
Future<List<Uint8List>> pdfToPngs(Uint8List pdf, {double dpi = 150}) async {
  final out = <Uint8List>[];
  await for (final page in Printing.raster(pdf, dpi: dpi)) {
    out.add(await page.toPng());
  }
  return out;
}

/// A file-name-safe version of [name] (keeps letters, numbers, spaces, - and _).
String safeFileName(String name) {
  final s = name.replaceAll(RegExp(r'[^A-Za-z0-9 _\-]'), '').trim().replaceAll(RegExp(r'\s+'), '_');
  return s.isEmpty ? 'export' : s;
}

/// Asks where to save [bytes] as [fileName]. Returns true when saved.
Future<bool> saveBytes(BuildContext context, Uint8List bytes, String fileName) async {
  if (kIsWeb) {
    // Browser (Windows / Mac / Chrome): straight to the Downloads folder.
    downloadFile(bytes, fileName);
    if (context.mounted) showMessage(context, 'Downloaded $fileName');
    return true;
  }
  final saved = await FilePicker.saveFile(dialogTitle: 'Save $fileName', fileName: fileName, bytes: bytes);
  if (saved == null) return false;
  if (context.mounted) showMessage(context, 'Saved $fileName');
  return true;
}

enum ExportAction { print, sharePdf, savePdf, savePng, saveExcel }

/// Bottom sheet with Print / Share / Save as PDF, PNG or Excel, then does it.
/// [pdf] builds the PDF; [xlsx] builds the Excel file (omit to hide that option).
Future<void> showExportSheet(
  BuildContext context, {
  required String title,
  required String fileBaseName,
  required Future<Uint8List> Function() pdf,
  Future<Uint8List> Function()? xlsx,
  ValueNotifier<bool>? includePhotos,
}) async {
  final action = await showModalBottomSheet<ExportAction>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(title, style: Theme.of(ctx).textTheme.titleMedium),
        ),
        if (includePhotos != null)
          ValueListenableBuilder<bool>(
            valueListenable: includePhotos,
            builder: (_, on, __) => SwitchListTile(
              secondary: const Icon(Icons.photo_outlined),
              title: const Text('Include product photos'),
              subtitle: const Text('In the PDF, picture and Excel file'),
              value: on,
              onChanged: (v) => includePhotos.value = v,
            ),
          ),
        ListTile(
          leading: const Icon(Icons.print_outlined),
          title: const Text('Print'),
          onTap: () => Navigator.pop(ctx, ExportAction.print),
        ),
        ListTile(
          leading: const Icon(Icons.share_outlined),
          title: const Text('Share as PDF'),
          subtitle: const Text('WhatsApp, email, Drive…'),
          onTap: () => Navigator.pop(ctx, ExportAction.sharePdf),
        ),
        ListTile(
          leading: const Icon(Icons.picture_as_pdf_outlined),
          title: const Text('Save as PDF'),
          onTap: () => Navigator.pop(ctx, ExportAction.savePdf),
        ),
        ListTile(
          leading: const Icon(Icons.image_outlined),
          title: const Text('Save as picture (PNG)'),
          onTap: () => Navigator.pop(ctx, ExportAction.savePng),
        ),
        if (xlsx != null)
          ListTile(
            leading: const Icon(Icons.table_chart_outlined),
            title: const Text('Save as Excel (.xlsx)'),
            onTap: () => Navigator.pop(ctx, ExportAction.saveExcel),
          ),
      ]),
    ),
  );
  if (action == null || !context.mounted) return;

  final base = safeFileName(fileBaseName);
  try {
    switch (action) {
      case ExportAction.print:
        final printBytes = await pdf();
        await Printing.layoutPdf(name: title, onLayout: (_) async => printBytes);
      case ExportAction.sharePdf:
        await Printing.sharePdf(bytes: await pdf(), filename: '$base.pdf');
      case ExportAction.savePdf:
        final pdfBytes = await pdf();
        if (context.mounted) await saveBytes(context, pdfBytes, '$base.pdf');
      case ExportAction.savePng:
        final pages = await pdfToPngs(await pdf());
        for (var i = 0; i < pages.length; i++) {
          if (!context.mounted) return;
          final name = pages.length == 1 ? '$base.png' : '${base}_page${i + 1}.png';
          final ok = await saveBytes(context, pages[i], name);
          if (!ok) break; // cancelled
        }
      case ExportAction.saveExcel:
        final xlsxBytes = await xlsx!();
        if (context.mounted) await saveBytes(context, xlsxBytes, '$base.xlsx');
    }
  } catch (e) {
    if (context.mounted) showError(context, e);
  }
}
