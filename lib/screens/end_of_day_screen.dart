import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;
import 'package:flutter/material.dart';

import '../data.dart';
import '../export.dart';
import '../order_docs.dart' show companyLegalName;
import '../pos.dart';
import '../report.dart';
import '../widgets.dart';

/// One product's sales on the day.
class _ItemTotal {
  final String name;
  final String sku;
  final String company;
  int sold = 0;
  int refunded = 0;
  double amount = 0; // paid by customers (after discount), before refunds
  double refundedAmount = 0;
  _ItemTotal(this.name, this.sku, this.company);
  int get net => sold - refunded;
  double get netAmount => amount - refundedAmount;
}

/// Everything the end of day report shows.
class _DayReport {
  final DateTime day;
  final List<Sale> sales; // made on the day
  final List<_ItemTotal> items;
  final int salesCount;
  final int units;
  final double gross; // before discounts
  final double discounts;
  final double total; // after discounts
  final double cash;
  final double card;
  final double credit;
  final int deliveries;
  final double deliveryCharges;
  final int reservedCount;
  final int reservedUnits;
  final double reservedValue;
  // Refunds paid out on the day (also for older sales).
  final double refundCash;
  final double refundCard;
  final double refundCredit;
  final int refundCount;

  _DayReport({
    required this.day,
    required this.sales,
    required this.items,
    required this.salesCount,
    required this.units,
    required this.gross,
    required this.discounts,
    required this.total,
    required this.cash,
    required this.card,
    required this.credit,
    required this.deliveries,
    required this.deliveryCharges,
    required this.reservedCount,
    required this.reservedUnits,
    required this.reservedValue,
    required this.refundCash,
    required this.refundCard,
    required this.refundCredit,
    required this.refundCount,
  });

  double get refunds => refundCash + refundCard + refundCredit;
  double get net => total - refunds;
  double get cashInDrawer => cash - refundCash;
}

bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;

Future<_DayReport> _build(DateTime day) async {
  final start = DateTime(day.year, day.month, day.day);
  final end = start.add(const Duration(days: 1)).subtract(const Duration(milliseconds: 1));
  // Sales from the last 30 days: the day's own sales, plus older ones refunded on the day.
  final recent = await Pos.col
      .where('createdAt', isGreaterThanOrEqualTo: Timestamp.fromDate(start.subtract(const Duration(days: 30))))
      .where('createdAt', isLessThanOrEqualTo: Timestamp.fromDate(end))
      .orderBy('createdAt', descending: true)
      .get();
  final all = recent.docs.map(Sale.fromDoc).toList();
  final sales = [for (final s in all) if (s.createdAt != null && _sameDay(s.createdAt!, start)) s];

  final items = <String, _ItemTotal>{};
  var units = 0;
  var gross = 0.0, discounts = 0.0, total = 0.0, cash = 0.0, card = 0.0, credit = 0.0;
  var deliveries = 0;
  var deliveryCharges = 0.0;
  var reservedCount = 0, reservedUnits = 0;
  var reservedValue = 0.0;
  for (final s in sales) {
    if (s.isReserved) {
      // Held stock, no money: listed separately, not in sales or takings.
      reservedCount++;
      reservedUnits += s.lines.fold<int>(0, (a, l) => a + l.refundable);
      reservedValue += s.net;
      continue;
    }
    deliveryCharges += s.deliveryCharge;
    units += s.units;
    gross += s.subtotal;
    discounts += s.discountAmount;
    total += s.total;
    cash += s.cashAmount;
    card += s.cardAmount;
    if (s.method == PayMethod.credit) credit += s.total;
    if (s.delivery) deliveries++;
    for (final l in s.lines) {
      final key = l.productId.isNotEmpty ? l.productId : '${l.name}|${l.sku}';
      final it = items.putIfAbsent(key, () => _ItemTotal(l.name, l.sku, l.companyName));
      it.sold += l.qty;
      it.refunded += l.refundedQty;
      it.amount += s.paidUnitPrice(l) * l.qty;
      it.refundedAmount += s.paidUnitPrice(l) * l.refundedQty;
    }
  }

  var rCash = 0.0, rCard = 0.0, rCredit = 0.0;
  var rCount = 0;
  for (final s in all) {
    if (s.isReserved) continue; // returned reserved stock moves no money
    for (final r in s.refunds) {
      if (r.at == null || !_sameDay(r.at!, start)) continue;
      rCount++;
      switch (r.method) {
        case PayMethod.card:
          rCard += r.total;
        case PayMethod.credit:
          rCredit += r.total;
        case PayMethod.reserved:
          break; // returned reserved stock: no money moves
        case PayMethod.cash:
        case PayMethod.split:
        case PayMethod.other:
          rCash += r.total;
      }
    }
  }

  final list = items.values.toList()
    ..sort((a, b) {
      final byQty = b.sold.compareTo(a.sold);
      return byQty != 0 ? byQty : a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  return _DayReport(
    day: start,
    sales: sales,
    items: list,
    salesCount: sales.length - reservedCount,
    units: units,
    gross: gross,
    discounts: discounts,
    total: total,
    cash: cash,
    card: card,
    credit: credit,
    deliveries: deliveries,
    deliveryCharges: deliveryCharges,
    reservedCount: reservedCount,
    reservedUnits: reservedUnits,
    reservedValue: reservedValue,
    refundCash: rCash,
    refundCard: rCard,
    refundCredit: rCredit,
    refundCount: rCount,
  );
}

/// End of day report: items sold and the money taken (cash / card / credit), discounts,
/// refunds and the cash that should be in the drawer. Print, share or save as PDF / PNG / Excel.
class EndOfDayScreen extends StatefulWidget {
  const EndOfDayScreen({super.key});

  @override
  State<EndOfDayScreen> createState() => _EndOfDayScreenState();
}

class _EndOfDayScreenState extends State<EndOfDayScreen> {
  DateTime _day = DateTime.now();
  late Future<_DayReport> _report = _build(_day);

  void _reload() => setState(() => _report = _build(_day));

  Future<void> _pickDay() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _day,
      firstDate: DateTime(now.year - 3),
      lastDate: now,
      helpText: 'End of day report for',
    );
    if (picked != null && mounted) {
      _day = picked;
      _reload();
    }
  }

  String get _dayLabel {
    final now = DateTime.now();
    if (_sameDay(_day, now)) return 'Today, ${formatDate(_day)}';
    if (_sameDay(_day, now.subtract(const Duration(days: 1)))) return 'Yesterday, ${formatDate(_day)}';
    return formatDate(_day);
  }

  List<(String, String)> _summary(_DayReport r) => [
        ('Sales', count(r.salesCount)),
        ('Items sold', count(r.units)),
        if (r.deliveries > 0) ('Deliveries', count(r.deliveries)),
        ('Sales before discount', money(r.gross)),
        ('Discounts given', r.discounts > 0 ? '−${money(r.discounts)}' : money(0)),
        if (r.deliveryCharges > 0) ('Delivery charges', money(r.deliveryCharges)),
        ('Total sales', money(r.total)),
        ('  Cash', money(r.cash)),
        ('  Card', money(r.card)),
        ('  Credit (to be paid)', money(r.credit)),
        ('Refunds (${r.refundCount})', r.refunds > 0 ? '−${money(r.refunds)}' : money(0)),
        if (r.refundCash > 0) ('  Cash refunds', '−${money(r.refundCash)}'),
        if (r.refundCard > 0) ('  Card refunds', '−${money(r.refundCard)}'),
        if (r.refundCredit > 0) ('  Credit refunds', '−${money(r.refundCredit)}'),
        ('Net sales', money(r.net)),
        if (r.reservedCount > 0) ('Reserved (no money taken)', '${r.reservedCount} · ${r.reservedUnits} items · ${money(r.reservedValue)}'),
        ('Cash in drawer (expected)', money(r.cashInDrawer)),
      ];

  TableData _itemsTable(_DayReport r) => TableData(
        title: 'End of day report – ${formatDate(r.day)}',
        headers: const ['Product', 'Barcode', 'Company', 'Sold', 'Refunded', 'Net qty', 'Amount (QAR)'],
        rows: [
          for (final it in r.items)
            [
              it.name,
              it.sku,
              it.company,
              count(it.sold),
              it.refunded > 0 ? count(it.refunded) : '',
              count(it.net),
              money(it.netAmount),
            ],
        ],
        numericColumns: const {3, 4, 5, 6},
        totals: [
          'TOTAL',
          '',
          '',
          count(r.items.fold<int>(0, (a, b) => a + b.sold)),
          count(r.items.fold<int>(0, (a, b) => a + b.refunded)),
          count(r.items.fold<int>(0, (a, b) => a + b.net)),
          money(r.items.fold<double>(0.0, (a, b) => a + b.netAmount)),
        ],
      );

  Future<void> _export(_DayReport r) async {
    final summaryText = _summary(r).map((e) => '${e.$1.trim()}: ${e.$2}').join('  ·  ');
    await showExportSheet(
      context,
      title: 'End of day – ${formatDate(r.day)}',
      fileBaseName: 'End_of_day_${r.day.year}-${r.day.month.toString().padLeft(2, '0')}-${r.day.day.toString().padLeft(2, '0')}',
      pdf: () => buildPdf(_itemsTable(r), filterText: '$companyLegalName  ·  $summaryText'),
      xlsx: () async {
        final rows = <XlsxRow>[
          ['$companyLegalName – End of day report'],
          ['Date', formatDate(r.day)],
          [],
          for (final e in _summary(r)) [e.$1.trim(), e.$2],
          [],
          ['Product', 'Barcode', 'Company', 'Sold', 'Refunded', 'Net qty', 'Amount (QAR)'],
          for (final it in r.items)
            [it.name, it.sku, it.company, it.sold, it.refunded, it.net, double.parse(it.netAmount.toStringAsFixed(2))],
        ];
        return buildXlsx(rows, sheetName: 'End of day', headerRows: 0, textColumns: const {1}, widths: const [40, 18, 18, 10, 10, 10, 16]);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return FutureBuilder<_DayReport>(
      future: _report,
      builder: (context, snap) {
        final r = snap.data;
        return Scaffold(
          appBar: AppBar(
            title: const Text('End of day report'),
            actions: [
              IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: _reload),
              IconButton(
                tooltip: 'Print, share or save (PDF, PNG, Excel)',
                icon: const Icon(Icons.ios_share),
                onPressed: r == null ? null : () => _export(r),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              OutlinedButton.icon(
                onPressed: _pickDay,
                icon: const Icon(Icons.calendar_today_outlined),
                label: Text(_dayLabel),
              ),
              const SizedBox(height: 12),
              if (snap.hasError)
                ErrorState(snap.error!)
              else if (r == null)
                const Loading()
              else ...[
                StatsRow([
                  ('Total sales', money(r.total)),
                  ('Items sold', count(r.units)),
                  ('Net', money(r.net)),
                ]),
                const SizedBox(height: 8),
                StatsRow([
                  ('Cash', money(r.cash)),
                  ('Card', money(r.card)),
                  ('Credit', money(r.credit)),
                ]),
                const SizedBox(height: 8),
                Card(
                  color: scheme.primaryContainer,
                  child: ListTile(
                    leading: Icon(Icons.point_of_sale, color: scheme.onPrimaryContainer),
                    title: Text('Cash in drawer (expected)', style: TextStyle(color: scheme.onPrimaryContainer)),
                    subtitle: Text('Cash taken minus cash refunds', style: TextStyle(color: scheme.onPrimaryContainer)),
                    trailing: Text(money(r.cashInDrawer),
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: scheme.onPrimaryContainer)),
                  ),
                ),
                const SectionTitle('Summary'),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Column(children: [
                      for (final e in _summary(r))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(children: [
                            Expanded(
                              child: Text(e.$1,
                                  style: TextStyle(
                                    color: e.$1.startsWith('  ') ? scheme.onSurfaceVariant : null,
                                    fontWeight: e.$1.startsWith('  ') ? null : FontWeight.w600,
                                  )),
                            ),
                            Text(e.$2, style: const TextStyle(fontWeight: FontWeight.w600)),
                          ]),
                        ),
                    ]),
                  ),
                ),
                SectionTitle('Items sold (${r.items.length})'),
                if (r.items.isEmpty)
                  const EmptyState(icon: Icons.inventory_2_outlined, title: 'Nothing sold on this day'),
                for (final it in r.items)
                  Card(
                    margin: const EdgeInsets.only(bottom: 6),
                    child: ListTile(
                      title: Text(it.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                      subtitle: Text([
                        if (it.company.isNotEmpty) it.company,
                        if (it.sku.isNotEmpty) it.sku,
                        if (it.refunded > 0) '${it.refunded} refunded',
                      ].join(' · ')),
                      trailing: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Text('× ${it.net}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                          Text(money(it.netAmount)),
                        ],
                      ),
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }
}
