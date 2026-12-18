import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import 'brand.dart';
import 'data.dart';
import 'export.dart';
import 'orders.dart';

// =====================================================================
//  Printouts for an order:
//   * Purchase order – retail price only.
//   * Delivery note  – wholesale price as the unit price, batch code and
//                      expiry date; never shows which storage unit an item
//                      came from (the app itself still shows it).
//  Both have the Beauty Souqa Trading logo and name, and a barcode image per item.
// =====================================================================

enum OrderDocType { purchaseOrder, deliveryNote, invoice }

/// Company details printed at the top of every purchase order / delivery note.
const companyLegalName = 'Beauty Souqa Trading';
const companyDetails = [
  'C.R. No: 208868',
  'Shop No: 06, Building No: 53, Street No: 185, Zone No: 55',
  'Al Azizyah – Qatar',
  'Contact no: +974 7153 8325',
];

String orderDocTitle(OrderDocType t) => switch (t) {
      OrderDocType.purchaseOrder => 'Purchase Order',
      OrderDocType.deliveryNote => 'Delivery Note',
      OrderDocType.invoice => 'Invoice',
    };

/// What a printout shows for one order line.
class DocLine {
  final String name;
  final String barcode;
  final int quantity;
  final double? retail;
  final double? wholesale;
  final String batch;
  final DateTime? expiry;
  final double? poPrice; // typed in by hand (null = retail)
  final double? dnPrice; // typed in by hand (null = wholesale)

  /// The units per batch (one row each on the delivery note / invoice).
  final List<BatchTake> parts;

  /// True when the batch / expiry was typed in by hand for the documents.
  final bool manual;
  const DocLine(this.name, this.barcode, this.quantity, this.retail, this.wholesale, this.batch, this.expiry,
      {this.poPrice, this.dnPrice, this.parts = const [], this.manual = false});

  /// "6464 · exp 01/03/2027 ×3, 6469 · exp …" for screens.
  String get batchText => parts.isEmpty
      ? 'No batch'
      : parts.map((p) => '${p.label}${parts.length > 1 ? ' ×${p.qty}' : ''}').join(', ');

  /// One row per batch for the printouts (same product, prices and barcode).
  List<DocLine> get rows => parts.length <= 1
      ? [this]
      : [
          for (final p in parts)
            DocLine(name, barcode, p.qty, retail, wholesale, p.code, p.expiry,
                poPrice: poPrice, dnPrice: dnPrice, parts: [p], manual: manual),
        ];
}

/// The price a document uses before anything is typed in: retail (PO) or wholesale (DN).
double? defaultDocPrice(OrderDocType t, DocLine l) => t == OrderDocType.purchaseOrder ? l.retail : l.wholesale;

/// The unit price a document prints: the hand-typed price if there is one, else the default.
double? docUnitPrice(OrderDocType t, DocLine l) =>
    (t == OrderDocType.purchaseOrder ? l.poPrice : l.dnPrice) ?? defaultDocPrice(t, l);

/// Line details for the printouts. The batch code and expiry date always come from the
/// product as it is NOW (an order line only keeps a copy from when it was added, which is
/// empty if the expiry was entered later). Each storage unit has its own batch, so the
/// details of the same barcode in other units are NOT used. Prices saved with the line are kept.
Future<List<DocLine>> docLines(PurchaseOrder o) async {
  final fs = FirebaseFirestore.instance;
  double? n(Object? v) => (v as num?)?.toDouble();

  // 1. The products themselves (current batch / expiry / retail price).
  final products = <String, Map<String, dynamic>>{};
  for (final id in {for (final l in o.lines) if (l.productId.isNotEmpty) l.productId}) {
    try {
      final p = await fs.collection('products').doc(id).get();
      if (p.exists) products[id] = p.data() ?? const {};
    } catch (_) {
      // deleted product or no access: use what the line has
    }
  }

  return [
    for (final l in o.lines)
      () {
        final own = products[l.productId];
        final currentSku = ((own?['sku'] as String?) ?? '').trim();
        // Which batches: typed in by hand > taken when the order was completed > what the
        // order would take now (draft) > the details copied when the line was added.
        List<BatchTake> parts;
        if (l.hasDocBatch) {
          parts = [BatchTake((l.docBatch ?? '').trim(), l.docExpiry, l.quantity)];
        } else if (l.taken.isNotEmpty) {
          parts = Batches.combine(l.taken);
        } else if (own != null) {
          final (_, t) = Batches.take(Batches.fromProductData(own), l.quantity, prefer: l.batchPref);
          parts = Batches.combine(t);
        } else {
          parts = [];
        }
        final rest = l.quantity - parts.fold<int>(0, (a, p) => a + p.qty);
        if (rest > 0) {
          parts = [
            ...parts,
            parts.isEmpty && (l.batchCode.isNotEmpty || l.expiryDate != null)
                ? BatchTake(l.batchCode, l.expiryDate, rest)
                : BatchTake('', null, rest),
          ];
        }
        if (parts.length > 1) parts = [for (final p in parts) if (p.qty > 0) p];
        final first = parts.isEmpty ? null : parts.first;
        return DocLine(
          l.productName,
          currentSku.isNotEmpty ? currentSku : l.sku, // the barcode as it is on the product now
          l.quantity,
          l.retailPrice ?? n(own?['retailPrice'] ?? own?['price']),
          // Delivery note / invoice price = the order's own unit price (starts as the wholesale
          // price and can be changed on the order), unless a different price was typed for the note.
          l.unitPrice,
          first?.code ?? '',
          first?.expiry,
          poPrice: l.poPrice,
          dnPrice: l.dnPrice,
          parts: parts,
          manual: l.hasDocBatch,
        );
      }(),
  ];
}

String _num(double? v) => v == null ? '' : v.toStringAsFixed(2);

/// The barcode image for a code: EAN-13 / EAN-8 / UPC-A when valid, otherwise Code 128.
/// True when [d] is a complete retail barcode whose last digit is the correct check digit.
bool _validGtin(String d) {
  if (!RegExp(r'^\d+$').hasMatch(d) || d.length < 8) return false;
  var sum = 0;
  for (var i = 0; i < d.length - 1; i++) {
    final digit = d.codeUnitAt(d.length - 2 - i) - 48;
    sum += i.isEven ? digit * 3 : digit;
  }
  return (10 - sum % 10) % 10 == d.codeUnitAt(d.length - 1) - 48;
}

/// The barcode exactly as saved on the product – never changed or extended.
/// Standard retail barcodes (EAN-13, EAN-8, UPC-A with a correct check digit) are drawn
/// in their own format; anything else is drawn as Code 128, which prints any text as it is.
pw.Widget _barcode(String code) {
  final c = code.trim();
  if (c.isEmpty) return pw.Text('-', style: const pw.TextStyle(fontSize: 8));
  pw.Barcode type = pw.Barcode.code128();
  if (_validGtin(c)) {
    if (c.length == 13) type = pw.Barcode.ean13();
    if (c.length == 8) type = pw.Barcode.ean8();
    if (c.length == 12) type = pw.Barcode.upcA();
  }
  if (!type.isValid(c)) type = pw.Barcode.code128();
  if (!type.isValid(c)) return pw.Text(c, style: const pw.TextStyle(fontSize: 8));
  return pw.BarcodeWidget(
    barcode: type,
    data: c,
    width: 112,
    height: 36,
    drawText: true,
    textStyle: const pw.TextStyle(fontSize: 7),
  );
}

Future<Uint8List> buildOrderDocPdf(PurchaseOrder o, OrderDocType type, {DateTime? date}) async {
  final all = await docLines(o);
  // Delivery note / invoice: one row per batch.
  final lines = type == OrderDocType.purchaseOrder ? all : [for (final l in all) ...l.rows];
  pw.ThemeData? theme;
  try {
    theme = pw.ThemeData.withFont(
      base: await PdfGoogleFonts.robotoRegular(),
      bold: await PdfGoogleFonts.robotoBold(),
    );
  } catch (_) {
    theme = null; // offline: built-in font
  }

  final plum = PdfColor.fromHex('#5B1F52');
  final title = orderDocTitle(type);
  // Delivery notes and invoices show batch code + expiry and the same (wholesale) prices.
  final isDn = type != OrderDocType.purchaseOrder;
  final isDelivery = type == OrderDocType.deliveryNote;
  final isInvoice = type == OrderDocType.invoice;
  final logo = pw.MemoryImage(brandLogoPng);
  final when = date ?? o.createdAt ?? DateTime.now();

  final headers = [
    '#',
    'Product',
    'Barcode',
    if (isDn) 'Batch code',
    if (isDn) 'Expiry',
    'Qty',
    'Unit price (QAR)',
    'Total (QAR)',
  ];
  final numericFrom = headers.length - 3; // Qty, unit price, total
  var units = 0;
  var total = 0.0;

  pw.Widget cell(String text, {bool bold = false, bool right = false, PdfColor? color}) => pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 5),
        child: pw.Text(text,
            textAlign: right ? pw.TextAlign.right : pw.TextAlign.left,
            style: pw.TextStyle(fontSize: 9, fontWeight: bold ? pw.FontWeight.bold : null, color: color)),
      );

  final rows = <pw.TableRow>[
    pw.TableRow(
      decoration: pw.BoxDecoration(color: plum),
      children: [
        for (var i = 0; i < headers.length; i++)
          cell(headers[i], bold: true, right: i >= numericFrom, color: PdfColors.white),
      ],
    ),
  ];
  for (var i = 0; i < lines.length; i++) {
    final l = lines[i];
    final price = docUnitPrice(type, l);
    final lineTotal = price == null ? null : price * l.quantity;
    units += l.quantity;
    total += lineTotal ?? 0;
    rows.add(pw.TableRow(
      verticalAlignment: pw.TableCellVerticalAlignment.middle,
      decoration: i.isOdd ? const pw.BoxDecoration(color: PdfColors.grey100) : null,
      children: [
        cell('${i + 1}'),
        cell(l.name),
        pw.Padding(padding: const pw.EdgeInsets.all(4), child: _barcode(l.barcode)),
        if (isDn) cell(l.batch.isEmpty ? '-' : l.batch),
        if (isDn) cell(l.expiry == null ? '-' : formatDate(l.expiry)),
        cell('${l.quantity}', right: true),
        cell(_num(price), right: true),
        cell(_num(lineTotal), right: true),
      ],
    ));
  }
  rows.add(pw.TableRow(children: [
    for (var i = 0; i < headers.length; i++)
      if (i == 1)
        cell('TOTAL', bold: true)
      else if (i == numericFrom)
        cell('$units', bold: true, right: true)
      else if (i == headers.length - 1)
        cell(total.toStringAsFixed(2), bold: true, right: true)
      else
        cell(''),
  ]));

  final widths = <int, pw.TableColumnWidth>{
    0: const pw.FixedColumnWidth(18),
    1: const pw.FlexColumnWidth(3),
    2: const pw.FixedColumnWidth(122),
    if (isDn) 3: const pw.FlexColumnWidth(1.3),
    if (isDn) 4: const pw.FixedColumnWidth(54),
    numericFrom: const pw.FixedColumnWidth(30),
    numericFrom + 1: const pw.FixedColumnWidth(62),
    numericFrom + 2: const pw.FixedColumnWidth(56),
  };

  pw.Widget info(String label, String value) => value.isEmpty
      ? pw.SizedBox()
      : pw.Padding(
          padding: const pw.EdgeInsets.only(bottom: 2),
          child: pw.RichText(
            text: pw.TextSpan(children: [
              pw.TextSpan(text: '$label: ', style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey700)),
              pw.TextSpan(text: value, style: const pw.TextStyle(fontSize: 9)),
            ]),
          ),
        );

  final doc = pw.Document(title: '$title ${o.number}');
  doc.addPage(pw.MultiPage(
    theme: theme,
    pageFormat: PdfPageFormat.a4,
    margin: const pw.EdgeInsets.fromLTRB(28, 28, 28, 36),
    header: (ctx) => pw.Column(children: [
      pw.Row(crossAxisAlignment: pw.CrossAxisAlignment.center, children: [
        pw.Image(logo, height: 54),
        pw.SizedBox(width: 10),
        pw.Expanded(
          child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            pw.Text(companyLegalName,
                style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold, color: plum)),
            pw.SizedBox(height: 2),
            for (final line in companyDetails)
              pw.Text(line, style: const pw.TextStyle(fontSize: 8.5, color: PdfColors.grey800)),
          ]),
        ),
        pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.end, children: [
          pw.Text(title.toUpperCase(),
              style: pw.TextStyle(fontSize: 16, fontWeight: pw.FontWeight.bold, letterSpacing: 1)),
          pw.Text('No. ${o.number}', style: const pw.TextStyle(fontSize: 10)),
          pw.Text('Date: ${formatDate(when)}', style: const pw.TextStyle(fontSize: 10)),
          if (type != OrderDocType.purchaseOrder && o.dueDate != null)
            pw.Text('Payment due: ${formatDate(o.dueDate)}',
                style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: plum)),
          pw.SizedBox(height: 3),
          // Scan this in the app (Orders → scan) to open the order and print it again.
          pw.BarcodeWidget(
            barcode: pw.Barcode.code128(),
            data: o.number,
            width: 120,
            height: 22,
            drawText: false,
          ),
        ]),
      ]),
      pw.SizedBox(height: 6),
      pw.Divider(color: plum, thickness: 1.2),
      pw.SizedBox(height: 4),
    ]),
    footer: (ctx) => pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
      pw.Text('$companyLegalName · $title ${o.number}', style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey600)),
      pw.Text('Page ${ctx.pageNumber} of ${ctx.pagesCount}',
          style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey600)),
    ]),
    build: (ctx) => [
      pw.Text(isInvoice ? 'Bill to' : (isDelivery ? 'Deliver to' : 'Customer'),
          style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: plum)),
      pw.SizedBox(height: 3),
      pw.Text(o.customerName, style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
      info('Phone', o.customerPhone),
      info('Email', o.customerEmail),
      info('Customer ref', o.customerRef),
      pw.SizedBox(height: 12),
      if (lines.isEmpty)
        pw.Text('No items.')
      else
        pw.Table(
          columnWidths: widths,
          border: const pw.TableBorder(
            horizontalInside: pw.BorderSide(color: PdfColors.grey300, width: 0.5),
            bottom: pw.BorderSide(color: PdfColors.grey500, width: 0.5),
          ),
          children: rows,
        ),
      if (o.notes.isNotEmpty) ...[
        pw.SizedBox(height: 12),
        info('Notes', o.notes),
      ],
      if (isInvoice) ...[
        pw.SizedBox(height: 14),
        pw.Row(mainAxisAlignment: pw.MainAxisAlignment.end, children: [
          pw.Container(
            width: 230,
            padding: const pw.EdgeInsets.all(10),
            decoration: pw.BoxDecoration(border: pw.Border.all(color: plum, width: 1)),
            child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.stretch, children: [
              pw.Row(children: [
                pw.Expanded(child: pw.Text('Invoice total', style: const pw.TextStyle(fontSize: 10))),
                pw.Text('QAR ${total.toStringAsFixed(2)}', style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold)),
              ]),
              pw.SizedBox(height: 4),
              pw.Row(children: [
                pw.Expanded(child: pw.Text('Payment status', style: const pw.TextStyle(fontSize: 10))),
                pw.Text(paymentStatusLabel(o.payment), style: const pw.TextStyle(fontSize: 10)),
              ]),
              if (o.dueDate != null) ...[
                pw.SizedBox(height: 4),
                pw.Row(children: [
                  pw.Expanded(child: pw.Text('Payment due', style: const pw.TextStyle(fontSize: 10))),
                  pw.Text(formatDate(o.dueDate), style: const pw.TextStyle(fontSize: 10)),
                ]),
              ],
              pw.Divider(color: PdfColors.grey400, thickness: 0.5),
              pw.Row(children: [
                pw.Expanded(
                    child: pw.Text('Amount due', style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold))),
                pw.Text('QAR ${(o.payment == PaymentStatus.paid ? 0 : total).toStringAsFixed(2)}',
                    style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold, color: plum)),
              ]),
            ]),
          ),
        ]),
        pw.SizedBox(height: 16),
        pw.Text('Thank you for your business.', style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey700)),
      ],
      if (isDelivery) ...[
        pw.SizedBox(height: 40),
        pw.Row(children: [
          for (final label in ['Delivered by', 'Received by (name)', 'Signature & date']) ...[
            pw.Expanded(
              child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
                pw.Container(height: 0.7, color: PdfColors.grey600),
                pw.SizedBox(height: 3),
                pw.Text(label, style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey700)),
              ]),
            ),
            if (label != 'Signature & date') pw.SizedBox(width: 20),
          ],
        ]),
      ],
    ],
  ));
  return doc.save();
}

/// The same document as a spreadsheet.
Future<Uint8List> buildOrderDocXlsx(PurchaseOrder o, OrderDocType type, {DateTime? date}) async {
  final isDn = type != OrderDocType.purchaseOrder; // delivery note or invoice
  final all = await docLines(o);
  final lines = isDn ? [for (final l in all) ...l.rows] : all;
  final when = date ?? o.createdAt ?? DateTime.now();
  final head = [
    'Product',
    'Barcode',
    if (isDn) 'Batch code',
    if (isDn) 'Expiry date',
    'Quantity',
    'Unit price (QAR)',
    'Total (QAR)',
  ];
  var units = 0;
  var total = 0.0;
  final rows = <XlsxRow>[
    [companyLegalName],
    for (final line in companyDetails) [line],
    [],
    ['${orderDocTitle(type)} ${o.number}'],
    ['Date', formatDate(when)],
    if (isDn && o.dueDate != null) ['Payment due', formatDate(o.dueDate)],
    ['Customer', o.customerName],
    if (o.customerRef.isNotEmpty) ['Customer ref', o.customerRef],
    [],
    head,
  ];
  for (final l in lines) {
    final price = docUnitPrice(type, l);
    final lineTotal = price == null ? null : price * l.quantity;
    units += l.quantity;
    total += lineTotal ?? 0;
    rows.add([
      l.name,
      l.barcode,
      if (isDn) l.batch,
      if (isDn) formatDate(l.expiry),
      l.quantity,
      price,
      lineTotal,
    ]);
  }
  rows.add(['TOTAL', null, if (isDn) null, if (isDn) null, units, null, total]);
  return buildXlsx(
    rows,
    sheetName: orderDocTitle(type),
    headerRows: 0,
    textColumns: {1, if (isDn) 2},
    widths: [40, 18, if (isDn) 14, if (isDn) 12, 10, 16, 14],
  );
}
