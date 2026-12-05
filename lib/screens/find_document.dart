import 'package:flutter/material.dart';

import '../auth.dart';
import '../orders.dart';
import '../pos.dart';
import '../widgets.dart';
import 'order_form_screen.dart';
import 'sales_screen.dart';
import 'scanner_screen.dart';

/// Receipt numbers look like S261204-095212-K7; order numbers like PO-261030-4821.
bool looksLikeReceiptNumber(String s) => RegExp(r'^S\d{6}-\d{6}-[A-Z0-9]{2}$').hasMatch(s.trim().toUpperCase());
bool looksLikeOrderNumber(String s) => RegExp(r'^PO-\d{6}-\d{3,6}$').hasMatch(s.trim().toUpperCase());

/// Scan the barcode on a receipt or an invoice / delivery note / purchase order and open it.
Future<void> scanAndOpenDocument(BuildContext context) async {
  final code = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const ScannerScreen()));
  if (code == null || !context.mounted) return;
  await openDocumentByNumber(context, code);
}

/// Opens the sale (receipt) or order (invoice …) with this number. Returns true if found.
Future<bool> openDocumentByNumber(BuildContext context, String raw) async {
  final number = raw.trim().toUpperCase();
  try {
    if (!looksLikeOrderNumber(number)) {
      final sale = await Pos.findByNumber(number);
      if (sale != null && context.mounted) {
        await Navigator.push(context, MaterialPageRoute(builder: (_) => SaleDetailScreen(saleId: sale.id)));
        return true;
      }
    }
    if (!looksLikeReceiptNumber(number) && Session.isAdmin(context)) {
      final order = await Orders.findByNumber(number);
      if (order != null && context.mounted) {
        await Navigator.push(context, MaterialPageRoute(builder: (_) => OrderFormScreen(order: order)));
        return true;
      }
    }
    if (context.mounted) showMessage(context, 'No receipt or order found for "$number".');
  } catch (e) {
    if (context.mounted) showError(context, e);
  }
  return false;
}
