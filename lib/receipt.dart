import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import 'brand.dart';
import 'data.dart';
import 'order_docs.dart' show companyLegalName, companyDetails;
import 'pos.dart';

/// Till receipt (80 mm roll; also fine as a PDF or picture).
Future<Uint8List> buildReceiptPdf(Sale s) async {
  pw.ThemeData? theme;
  try {
    theme = pw.ThemeData.withFont(
      base: await PdfGoogleFonts.robotoRegular(),
      bold: await PdfGoogleFonts.robotoBold(),
    );
  } catch (_) {
    theme = null;
  }
  String m(double v) => v.toStringAsFixed(2);
  const small = pw.TextStyle(fontSize: 8);
  final bold = pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold);
  final when = s.createdAt ?? DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');

  pw.Widget row(String left, String right, {pw.TextStyle? style}) => pw.Row(children: [
        pw.Expanded(child: pw.Text(left, style: style ?? const pw.TextStyle(fontSize: 9))),
        pw.Text(right, style: style ?? const pw.TextStyle(fontSize: 9)),
      ]);

  final doc = pw.Document(title: 'Receipt ${s.number}');
  doc.addPage(pw.Page(
    theme: theme,
    pageFormat: PdfPageFormat.roll80.copyWith(marginLeft: 10, marginRight: 10, marginTop: 10, marginBottom: 10),
    build: (ctx) => pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.stretch, children: [
      pw.Center(child: pw.Image(pw.MemoryImage(brandLogoPng), height: 44)),
      pw.SizedBox(height: 4),
      pw.Text(companyLegalName, textAlign: pw.TextAlign.center, style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
      for (final line in companyDetails) pw.Text(line, textAlign: pw.TextAlign.center, style: small),
      pw.Divider(thickness: 0.5),
      row('Receipt', s.number, style: bold),
      row('Date', '${formatDate(when)} ${two(when.hour)}:${two(when.minute)}'),
      if (s.createdByName.isNotEmpty) row('Served by', s.createdByName),
      if (s.customerName.isNotEmpty) row('Customer', s.customerName),
      if (s.customerPhone.isNotEmpty) row('Phone', s.customerPhone),
      if (s.delivery) ...[
        row('Order type', 'Home delivery', style: bold),
        if (s.deliveryAddress.isNotEmpty) pw.Text('Deliver to: ${s.deliveryAddress}', style: small),
      ],
      pw.Divider(thickness: 0.5),
      for (final l in s.lines) ...[
        pw.Text(l.name, style: const pw.TextStyle(fontSize: 9)),
        row('  ${l.qty} x ${m(l.unitPrice)}${l.originalPrice != null ? '  (was ${m(l.originalPrice!)})' : ''}', m(l.total)),
        if (l.batches.isNotEmpty)
          pw.Text('  Batch ${l.batches.map((b) => '${b.label}${l.batches.length > 1 ? ' x${b.qty}' : ''}').join(', ')}', style: small),
        if (l.refundedQty > 0) row('  refunded ${l.refundedQty}', '-${m(s.paidUnitPrice(l) * l.refundedQty)}', style: small),
        pw.SizedBox(height: 2),
      ],
      pw.Divider(thickness: 0.5),
      row('Items', '${s.units}'),
      if (s.discountAmount > 0) ...[
        row('Subtotal', m(s.subtotal)),
        row(s.discountIsAmount
                ? 'Discount (goodwill)'
                : 'Discount ${s.discountPercent == s.discountPercent.roundToDouble() ? s.discountPercent.toStringAsFixed(0) : s.discountPercent.toStringAsFixed(1)}%',
            '-${m(s.discountAmount)}'),
      ],
      if (s.deliveryCharge > 0) row('Delivery charge', m(s.deliveryCharge)),
      row('TOTAL (QAR)', m(s.total), style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold)),
      row('Paid by', payMethodLabel(s.method)),
      if (s.method == PayMethod.split) ...[
        row('  Card', m(s.cardAmount)),
        row('  Cash', m(s.cashAmount)),
      ],
      if (s.method == PayMethod.credit) row('Amount owed', m(s.creditDue), style: bold),
      if (s.received != null) row('Cash received', m(s.received!)),
      if (s.change != null) row('Change', m(s.change!)),
      if (s.refundedTotal > 0) ...[
        pw.SizedBox(height: 4),
        row('Refunded (QAR)', '-${m(s.refundedTotal)}', style: bold),
        row('Net (QAR)', m(s.net), style: bold),
      ],
      if (s.note.isNotEmpty) ...[pw.SizedBox(height: 4), pw.Text(s.note, style: small)],
      pw.Divider(thickness: 0.5),
      pw.Text('Thank you for shopping with us!', textAlign: pw.TextAlign.center, style: const pw.TextStyle(fontSize: 9)),
      pw.SizedBox(height: 6),
      pw.Center(
        child: pw.BarcodeWidget(
          barcode: pw.Barcode.code128(),
          data: s.number,
          width: 160,
          height: 34,
          drawText: true, // receipt number under the bars; scan it in the app to find this sale
          textStyle: const pw.TextStyle(fontSize: 7),
        ),
      ),
    ]),
  ));
  return doc.save();
}
