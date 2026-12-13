import 'dart:typed_data';

import 'package:flutter/material.dart' show BuildContext, ValueNotifier;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import 'brand.dart';
import 'data.dart';
import 'export.dart';
import 'widgets.dart';

/// A table ready to show on screen or print.
class TableData {
  final String title;
  final List<String> headers;
  final List<List<String>> rows;

  /// Column indexes that hold numbers (right-aligned).
  final Set<int> numericColumns;

  /// Optional totals row (same length as headers).
  final List<String>? totals;

  /// Optional per-row highlight: 0 = normal, 1 = needs ordering (amber), 2 = out of stock (red).
  final List<int>? rowHighlights;

  const TableData({
    required this.title,
    required this.headers,
    required this.rows,
    this.numericColumns = const {},
    this.totals,
    this.rowHighlights,
  });
}

// ---------------- Building the three tables ----------------

/// Removes the given column indexes from headers, rows and totals (used to hide prices).
TableData _withoutColumns(TableData t, Set<int> drop) {
  if (drop.isEmpty) return t;
  List<String> keep(List<String> r) => [for (var i = 0; i < r.length; i++) if (!drop.contains(i)) r[i]];
  final numeric = <int>{};
  var newIndex = 0;
  for (var i = 0; i < t.headers.length; i++) {
    if (drop.contains(i)) continue;
    if (t.numericColumns.contains(i)) numeric.add(newIndex);
    newIndex++;
  }
  return TableData(
    title: t.title,
    headers: keep(t.headers),
    rows: [for (final r in t.rows) keep(r)],
    numericColumns: numeric,
    totals: t.totals == null ? null : keep(t.totals!),
    rowHighlights: t.rowHighlights,
  );
}

TableData companiesTable(List<Company> companies, List<Store> stores, List<Product> products, {bool showPrices = true}) {
  final rows = <List<String>>[];
  var tStores = 0, tProducts = 0, tUnits = 0;
  var tValue = 0.0;
  for (final c in companies) {
    final s = stores.where((x) => x.companyId == c.id).length;
    final ps = products.where((x) => x.companyId == c.id).toList();
    final units = ps.fold<int>(0, (sum, p) => sum + p.quantity);
    final value = ps.fold<double>(0, (sum, p) => sum + p.value);
    tStores += s;
    tProducts += ps.length;
    tUnits += units;
    tValue += value;
    rows.add([c.name, c.description, count(s), count(ps.length), count(units), money(value)]);
  }
  final t = TableData(
    title: 'Companies',
    headers: const ['Company', 'Description', 'Stores', 'Products', 'Units', 'Stock value (retail)'],
    rows: rows,
    numericColumns: const {2, 3, 4, 5},
    totals: ['TOTAL', '', count(tStores), count(tProducts), count(tUnits), money(tValue)],
  );
  return showPrices ? t : _withoutColumns(t, {5});
}

TableData storesTable(List<Store> stores, List<Company> companies, List<Product> products, {bool showPrices = true}) {
  final companyName = {for (final c in companies) c.id: c.name};
  final rows = <List<String>>[];
  var tProducts = 0, tUnits = 0;
  var tValue = 0.0;
  for (final s in stores) {
    final ps = products.where((x) => x.storeId == s.id).toList();
    final units = ps.fold<int>(0, (sum, p) => sum + p.quantity);
    final value = ps.fold<double>(0, (sum, p) => sum + p.value);
    tProducts += ps.length;
    tUnits += units;
    tValue += value;
    rows.add([s.name, companyName[s.companyId] ?? '', s.address, count(ps.length), count(units), money(value)]);
  }
  final t = TableData(
    title: 'Stores',
    headers: const ['Store', 'Company', 'Address', 'Products', 'Units', 'Stock value (retail)'],
    rows: rows,
    numericColumns: const {3, 4, 5},
    totals: ['TOTAL', '', '', count(tProducts), count(tUnits), money(tValue)],
  );
  return showPrices ? t : _withoutColumns(t, {5});
}

TableData productsTable(
  List<Product> products,
  List<Company> companies,
  List<Store> stores, {
  bool showPrices = true,
  bool needsOrderingOnly = false,
}) {
  if (needsOrderingOnly) products = products.where((p) => p.needsOrdering).toList();
  final highlights = <int>[];
  final companyName = {for (final c in companies) c.id: c.name};
  final storeName = {for (final s in stores) s.id: s.name};
  var tUnits = 0;
  var tValue = 0.0;
  final rows = <List<String>>[];
  for (final p in products) {
    tUnits += p.quantity;
    tValue += p.value;
    rows.add([
      p.name,
      p.sku,
      companyName[p.companyId] ?? '',
      storeName[p.storeId] ?? '',
      formatPrice(p.prices.cost),
      formatPrice(p.prices.wholesale),
      formatPrice(p.prices.retail),
      count(p.quantity),
      money(p.value),
      p.stockStatus,
    ]);
    highlights.add(p.isOutOfStock ? 2 : (p.needsOrdering ? 1 : 0));
  }
  final t = TableData(
    title: needsOrderingOnly ? 'Products to order' : 'Products',
    headers: const [
      'Product', 'SKU', 'Company', 'Store', 'Cost', 'Wholesale', 'Retail', 'Qty', 'Value (retail)', 'Stock status',
    ],
    rows: rows,
    numericColumns: const {4, 5, 6, 7, 8},
    totals: ['TOTAL', '', '', '', '', '', '', count(tUnits), money(tValue), ''],
    rowHighlights: highlights,
  );
  // Staff keep Retail; cost, wholesale and value are hidden.
  return showPrices ? t : _withoutColumns(t, {4, 5, 8});
}

// ---------------- PDF / printing ----------------

String _two(int n) => n.toString().padLeft(2, '0');

String _timestamp() {
  final n = DateTime.now();
  return '${_two(n.day)}/${_two(n.month)}/${n.year} ${_two(n.hour)}:${_two(n.minute)}';
}

/// [rowImages] (one per row, null = none) adds a Photo column at the left.
Future<Uint8List> buildPdf(TableData t, {String filterText = '', List<Uint8List?>? rowImages}) async {
  // Roboto supports more characters than the built-in font; fall back if offline.
  pw.ThemeData? theme;
  try {
    theme = pw.ThemeData.withFont(
      base: await PdfGoogleFonts.robotoRegular(),
      bold: await PdfGoogleFonts.robotoBold(),
    );
  } catch (_) {
    theme = null;
  }

  final align = <int, pw.Alignment>{for (final i in t.numericColumns) i: pw.Alignment.centerRight};
  final subtitle = [if (filterText.isNotEmpty) filterText, 'Generated ${_timestamp()}'].join('   |   ');

  final doc = pw.Document(title: t.title);
  doc.addPage(
    pw.MultiPage(
      theme: theme,
      pageFormat: PdfPageFormat.a4.landscape,
      margin: const pw.EdgeInsets.all(28),
      header: (ctx) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Text(appName.toUpperCase(),
              style: pw.TextStyle(fontSize: 9, letterSpacing: 2, color: PdfColor.fromHex('#5B1F52'))),
          pw.Text(t.title, style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
          pw.SizedBox(height: 2),
          pw.Text(subtitle, style: pw.TextStyle(fontSize: 9, color: PdfColors.grey700)),
          pw.SizedBox(height: 10),
        ],
      ),
      footer: (ctx) => pw.Align(
        alignment: pw.Alignment.centerRight,
        child: pw.Text('Page ${ctx.pageNumber} of ${ctx.pagesCount}',
            style: pw.TextStyle(fontSize: 8, color: PdfColors.grey600)),
      ),
      build: (ctx) => [
        if (t.rows.isEmpty)
          pw.Text('No records.')
        else if (rowImages != null)
          _tableWithPhotos(t, rowImages)
        else
          pw.TableHelper.fromTextArray(
            headers: t.headers,
            data: [...t.rows, if (t.totals != null) t.totals!],
            headerStyle: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 9, color: PdfColors.white),
            headerDecoration: pw.BoxDecoration(color: PdfColor.fromHex('#5B1F52')),
            cellStyle: pw.TextStyle(fontSize: 9),
            cellAlignments: align,
            headerAlignments: align,
            oddRowDecoration: pw.BoxDecoration(color: PdfColors.grey100),
            border: pw.TableBorder.all(color: PdfColors.grey400, width: 0.5),
            cellPadding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 4),
          ),
      ],
    ),
  );
  return doc.save();
}

pw.Widget _tableWithPhotos(TableData t, List<Uint8List?> images) {
  final plum = PdfColor.fromHex('#5B1F52');
  pw.Widget cell(String text, int col, {bool header = false, bool bold = false}) => pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 4),
        child: pw.Text(
          text,
          textAlign: t.numericColumns.contains(col) ? pw.TextAlign.right : pw.TextAlign.left,
          style: pw.TextStyle(
            fontSize: 9,
            fontWeight: header || bold ? pw.FontWeight.bold : null,
            color: header ? PdfColors.white : null,
          ),
        ),
      );
  pw.Widget photo(Uint8List? bytes) {
    if (bytes == null) return pw.SizedBox(width: 44, height: 44);
    try {
      return pw.Padding(
        padding: const pw.EdgeInsets.all(3),
        child: pw.Image(pw.MemoryImage(bytes), width: 44, height: 44, fit: pw.BoxFit.contain),
      );
    } catch (_) {
      return pw.SizedBox(width: 44, height: 44);
    }
  }

  return pw.Table(
    border: pw.TableBorder.all(color: PdfColors.grey400, width: 0.5),
    columnWidths: {0: const pw.FixedColumnWidth(50)},
    defaultVerticalAlignment: pw.TableCellVerticalAlignment.middle,
    children: [
      pw.TableRow(
        repeat: true,
        decoration: pw.BoxDecoration(color: plum),
        children: [
          cell('Photo', -1, header: true),
          for (var i = 0; i < t.headers.length; i++) cell(t.headers[i], i, header: true),
        ],
      ),
      for (var r = 0; r < t.rows.length; r++)
        pw.TableRow(
          decoration: r.isOdd ? const pw.BoxDecoration(color: PdfColors.grey100) : null,
          children: [
            photo(r < images.length ? images[r] : null),
            for (var i = 0; i < t.rows[r].length; i++) cell(t.rows[r][i], i),
          ],
        ),
      if (t.totals != null)
        pw.TableRow(children: [
          pw.SizedBox(),
          for (var i = 0; i < t.totals!.length; i++) cell(t.totals![i], i, bold: true),
        ]),
    ],
  );
}

/// Opens the system print dialog (Android / iOS), which also offers "Save as PDF".
Future<void> printTable(TableData t, {String filterText = ''}) async {
  final bytes = await buildPdf(t, filterText: filterText);
  await Printing.layoutPdf(name: t.title, onLayout: (_) async => bytes);
}

/// Shares the table as a PDF file (email, WhatsApp, Drive, etc.).
Future<void> shareTable(TableData t, {String filterText = ''}) async {
  final bytes = await buildPdf(t, filterText: filterText);
  await Printing.sharePdf(bytes: bytes, filename: '${t.title.toLowerCase()}.pdf');
}

/// The table as an Excel file: number columns become real numbers, the SKU column stays text.
Uint8List tableToXlsx(TableData t) {
  final skuCol = t.headers.indexWhere((h) => h == 'SKU' || h == 'Barcode');
  Object? value(int col, String text) {
    if (!t.numericColumns.contains(col) || text.trim().isEmpty) return text;
    final v = parseMoney(text);
    if (v == null) return text;
    return v == v.roundToDouble() && !text.contains('.') ? v.toInt() : v;
  }

  return buildXlsx(
    [
      t.headers,
      for (final r in t.rows) [for (var i = 0; i < r.length; i++) value(i, r[i])],
      if (t.totals != null) [for (var i = 0; i < t.totals!.length; i++) value(i, t.totals![i])],
    ],
    sheetName: t.title,
    textColumns: {if (skuCol >= 0) skuCol},
    widths: [for (final h in t.headers) h == 'Product' || h == 'Description' || h == 'Address' ? 36.0 : 16.0],
  );
}

/// Every product with all its details as an Excel file.
/// Staff ([showPrices] false) get no cost or wholesale columns.
/// [images] (product id → photo) adds a Photo column with the pictures.
Uint8List allProductsXlsx(List<Product> products, List<Company> companies, List<Store> stores,
    {required bool showPrices, Map<String, Uint8List> images = const {}}) {
  final companyName = {for (final c in companies) c.id: c.name};
  final storeName = {for (final s in stores) s.id: s.name};
  final sorted = [...products]..sort((a, b) {
      final byCompany = (companyName[a.companyId] ?? '').toLowerCase().compareTo((companyName[b.companyId] ?? '').toLowerCase());
      if (byCompany != 0) return byCompany;
      final byStore = (storeName[a.storeId] ?? '').toLowerCase().compareTo((storeName[b.storeId] ?? '').toLowerCase());
      return byStore != 0 ? byStore : a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  final withPhotos = images.isNotEmpty;
  final rowImages = <int, Uint8List>{};
  for (var i = 0; i < sorted.length; i++) {
    final img = images[sorted[i].id];
    if (img != null) rowImages[i + 1] = img; // +1: header row
  }
  return buildXlsx(
    [
      [
        if (withPhotos) 'Photo',
        'Product name', 'Barcode', 'Company', 'Storage unit', 'Quantity', 'Reorder level',
        if (showPrices) 'Cost price (QAR)',
        if (showPrices) 'Wholesale price (QAR)',
        'Retail price (QAR)', 'Batch code', 'Expiry date', 'Stock status', 'Description',
      ],
      for (final p in sorted)
        [
          if (withPhotos) null,
          p.name,
          p.sku,
          companyName[p.companyId] ?? '',
          storeName[p.storeId] ?? '',
          p.quantity,
          p.effectiveReorderLevel,
          if (showPrices) p.prices.cost,
          if (showPrices) p.prices.wholesale,
          p.prices.retail,
          // Several batches: all of them, e.g. "6464 ×3 (exp 01/03/2027); 6469 ×15 (…)".
          p.batches.length > 1 ? Batches.summary(p.batches) : p.batchCode,
          formatDate(p.expiryDate), // the batch that expires first
          p.isExpired ? 'Expired' : p.stockStatus,
          p.description,
        ],
    ],
    sheetName: 'Products',
    textColumns: {withPhotos ? 2 : 1},
    widths: [
      if (withPhotos) 9,
      40, 18, 18, 18, 10, 12, if (showPrices) 14, if (showPrices) 18, 16, 14, 12, 15, 30,
    ],
    images: rowImages,
  );
}

/// Print, share, or save the table as PDF, PNG or Excel.
Future<void> exportTable(BuildContext context, TableData t, {String filterText = ''}) => showExportSheet(
      context,
      title: t.title,
      fileBaseName: t.title,
      pdf: () => buildPdf(t, filterText: filterText),
      xlsx: () async => tableToXlsx(t),
    );

/// Print, share, or save a list of products as PDF, PNG or Excel (all product details in Excel),
/// optionally with their photos. [scope] names what is exported, e.g. "All products",
/// a company, or "Company · Store".
Future<void> exportProducts(
  BuildContext context, {
  required String scope,
  required List<Product> products,
  required List<Company> companies,
  required List<Store> stores,
  required bool isAdmin,
}) async {
  final d = DateTime.now();
  final stamp = '${d.year}-${_two(d.month)}-${_two(d.day)}';
  final withPhotos = products.where((p) => p.hasImage).length;
  // Photos on by default for a store or company; for very long lists they make big files.
  final photos = ValueNotifier<bool>(withPhotos > 0 && products.length <= 300);
  Map<String, Uint8List>? loaded;
  Future<Map<String, Uint8List>> images() async {
    if (!photos.value) return const {};
    return loaded ??= await loadProductImages(products);
  }

  final table = productsTable(products, companies, stores, showPrices: isAdmin);
  try {
    await showExportSheet(
      context,
      title: '$scope – products',
      fileBaseName: '${scope}_products_$stamp',
      includePhotos: withPhotos > 0 ? photos : null,
      pdf: () async {
        final imgs = await images();
        return buildPdf(
          table,
          filterText: scope,
          rowImages: imgs.isEmpty ? null : [for (final p in products) imgs[p.id]],
        );
      },
      xlsx: () async => allProductsXlsx(products, companies, stores, showPrices: isAdmin, images: await images()),
    );
  } finally {
    photos.dispose();
  }
}

/// Photos of these products (id → bytes), read from the phone's cache where possible.
Future<Map<String, Uint8List>> loadProductImages(List<Product> products) async {
  final out = <String, Uint8List>{};
  final withImage = products.where((p) => p.hasImage).toList();
  for (var i = 0; i < withImage.length; i += 10) {
    final part = withImage.skip(i).take(10).toList();
    final bytes = await Future.wait(part.map(Db.productImage));
    for (var j = 0; j < part.length; j++) {
      final b = bytes[j];
      if (b != null) out[part[j].id] = b;
    }
  }
  return out;
}
