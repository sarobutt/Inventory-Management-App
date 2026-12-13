import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../auth.dart';
import '../data.dart';
import '../export.dart';
import '../pos.dart';
import '../receipt.dart';
import '../report.dart';
import '../widgets.dart';
import 'customers_screen.dart';
import 'end_of_day_screen.dart';
import 'find_document.dart';

enum _Range { today, yesterday, week, month }

/// Till sales with totals by payment method; open one to reprint its receipt or refund it.
class SalesScreen extends StatefulWidget {
  const SalesScreen({super.key});

  @override
  State<SalesScreen> createState() => _SalesScreenState();
}

class _SalesScreenState extends State<SalesScreen> {
  _Range _range = _Range.today;
  late Stream<List<Sale>> _sales = _watch();

  (DateTime, DateTime) get _bounds {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final endOfToday = today.add(const Duration(days: 1)).subtract(const Duration(milliseconds: 1));
    return switch (_range) {
      _Range.today => (today, endOfToday),
      _Range.yesterday => (today.subtract(const Duration(days: 1)), today.subtract(const Duration(milliseconds: 1))),
      _Range.week => (today.subtract(const Duration(days: 6)), endOfToday),
      _Range.month => (today.subtract(const Duration(days: 29)), endOfToday),
    };
  }

  String get _rangeLabel => switch (_range) {
        _Range.today => 'Today',
        _Range.yesterday => 'Yesterday',
        _Range.week => 'Last 7 days',
        _Range.month => 'Last 30 days',
      };

  Stream<List<Sale>> _watch() {
    final (from, to) = _bounds;
    return Pos.watch(from: from, to: to);
  }

  TableData _table(List<Sale> sales) {
    String two(int n) => n.toString().padLeft(2, '0');
    var total = 0.0;
    var refunded = 0.0;
    var units = 0;
    final rows = <List<String>>[];
    for (final s in sales) {
      final t = s.createdAt;
      total += s.total;
      refunded += s.refundedTotal;
      units += s.units;
      rows.add([
        s.number,
        t == null ? '' : '${formatDate(t)} ${two(t.hour)}:${two(t.minute)}',
        s.createdByName,
        [s.customerName, s.customerPhone].where((x) => x.isNotEmpty).join(' '),
        s.delivery ? 'Delivery' : 'In store',
        s.discountAmount > 0 ? s.discountLabel : '',
        payMethodLabel(s.method),
        count(s.units),
        money(s.total),
        s.refundedTotal > 0 ? money(s.refundedTotal) : '',
        money(s.net),
        s.statusLabel,
      ]);
    }
    return TableData(
      title: 'Till sales – $_rangeLabel',
      headers: const [
        'Receipt', 'Date', 'Served by', 'Customer', 'Type', 'Discount', 'Paid by', 'Items', 'Total', 'Refunded', 'Net', 'Status'
      ],
      rows: rows,
      numericColumns: const {7, 8, 9, 10},
      totals: ['TOTAL', '', '', '', '', '', '', count(units), money(total), money(refunded), money(total - refunded), ''],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return StreamBuilder<List<Sale>>(
      stream: _sales,
      builder: (context, snap) {
        final sales = snap.data;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Sales & refunds'),
            actions: [
              IconButton(
                tooltip: 'Scan a receipt barcode',
                icon: const Icon(Icons.qr_code_scanner),
                onPressed: () => scanAndOpenDocument(context),
              ),
              IconButton(
                tooltip: 'Customers',
                icon: const Icon(Icons.people_outline),
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CustomersScreen())),
              ),
              IconButton(
                tooltip: 'End of day report',
                icon: const Icon(Icons.summarize_outlined),
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const EndOfDayScreen())),
              ),
              IconButton(
                tooltip: 'Share or save (PDF, PNG, Excel)',
                icon: const Icon(Icons.ios_share),
                onPressed: sales == null || sales.isEmpty ? null : () => exportTable(context, _table(sales)),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              Wrap(spacing: 8, children: [
                for (final r in _Range.values)
                  ChoiceChip(
                    label: Text(switch (r) {
                      _Range.today => 'Today',
                      _Range.yesterday => 'Yesterday',
                      _Range.week => '7 days',
                      _Range.month => '30 days',
                    }),
                    selected: _range == r,
                    onSelected: (_) => setState(() {
                      _range = r;
                      _sales = _watch();
                    }),
                  ),
              ]),
              const SizedBox(height: 12),
              if (snap.hasError)
                ErrorState(snap.error!)
              else if (sales == null)
                const Loading()
              else ...[
                _Totals(sales: sales),
                SectionTitle('${sales.length} ${sales.length == 1 ? 'sale' : 'sales'} · $_rangeLabel'),
                if (sales.isEmpty)
                  const EmptyState(icon: Icons.point_of_sale, title: 'No sales yet', hint: 'Sales made on the till show here.'),
                for (final s in sales)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: CircleAvatar(
                        backgroundColor: s.refundedTotal > 0 ? scheme.errorContainer : scheme.primaryContainer,
                        child: Icon(
                          switch (s.method) {
                            PayMethod.card => Icons.credit_card,
                            PayMethod.cash => Icons.payments_outlined,
                            PayMethod.credit => Icons.schedule,
                            PayMethod.split => Icons.call_split,
                            PayMethod.reserved => Icons.bookmark_added_outlined,
                            PayMethod.other => Icons.more_horiz,
                          },
                          color: s.refundedTotal > 0 ? scheme.onErrorContainer : scheme.onPrimaryContainer,
                        ),
                      ),
                      title: Text('${money(s.total)} · ${s.units} ${s.units == 1 ? 'item' : 'items'}'),
                      subtitle: Text([
                        s.number,
                        if (s.createdAt != null)
                          '${s.createdAt!.hour.toString().padLeft(2, '0')}:${s.createdAt!.minute.toString().padLeft(2, '0')}',
                        if (s.customerName.isNotEmpty) s.customerName,
                        payMethodLabel(s.method),
                        if (s.delivery) 'Delivery',
                        if (s.discountAmount > 0) '−${s.discountLabel}',
                        if (s.refundedTotal > 0) '${s.statusLabel} ${money(s.refundedTotal)}',
                      ].join(' · ')),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => SaleDetailScreen(saleId: s.id)),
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

class _Totals extends StatelessWidget {
  final List<Sale> sales;
  const _Totals({required this.sales});

  @override
  Widget build(BuildContext context) {
    var refunds = 0.0;
    var total = 0.0;
    var cash = 0.0;
    var card = 0.0;
    var credit = 0.0;
    var reserved = 0.0;
    for (final s in sales) {
      if (s.isReserved) {
        reserved += s.net; // held stock, no money
        continue;
      }
      total += s.total;
      refunds += s.refundedTotal;
      cash += s.cashAmount;
      card += s.cardAmount;
      credit += s.method == PayMethod.credit ? s.total : 0;
    }
    return Column(children: [
      StatsRow([
        ('Sales', money(total)),
        ('Refunds', money(refunds)),
        ('Net', money(total - refunds)),
      ]),
      const SizedBox(height: 8),
      StatsRow([
        ('Cash', money(cash)),
        ('Card', money(card)),
        ('Credit', money(credit)),
        ('Reserved', money(reserved)),
      ]),
    ]);
  }
}

/// One sale: items, payment, refunds; reprint the receipt; refund (admins).
class SaleDetailScreen extends StatelessWidget {
  final String saleId;
  const SaleDetailScreen({super.key, required this.saleId});

  @override
  Widget build(BuildContext context) {
    final isAdmin = Session.isAdmin(context);
    final scheme = Theme.of(context).colorScheme;
    return StreamBuilder<Sale?>(
      stream: Pos.watchOne(saleId),
      builder: (context, snap) {
        if (snap.hasError) return Scaffold(appBar: AppBar(), body: ErrorState(snap.error!));
        if (!snap.hasData) return Scaffold(appBar: AppBar(), body: const Loading());
        final s = snap.data;
        if (s == null) {
          return Scaffold(appBar: AppBar(), body: const EmptyState(icon: Icons.delete_outline, title: 'Sale not found'));
        }
        final t = s.createdAt;
        String two(int n) => n.toString().padLeft(2, '0');
        return Scaffold(
          appBar: AppBar(
            title: Text(s.number),
            actions: [
              IconButton(
                tooltip: 'Receipt',
                icon: const Icon(Icons.receipt_outlined),
                onPressed: () => showExportSheet(
                  context,
                  title: 'Receipt ${s.number}',
                  fileBaseName: 'Receipt_${s.number}',
                  pdf: () => buildReceiptPdf(s),
                ),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              StatsRow([
                ('Total', money(s.total)),
                ('Paid by', payMethodLabel(s.method)),
                ('Status', s.statusLabel),
              ]),
              const SizedBox(height: 8),
              if (s.customerName.isNotEmpty || s.customerPhone.isNotEmpty)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.person_outline),
                    title: Text(s.customerName.isEmpty ? 'Customer' : s.customerName),
                    subtitle: Text([
                      if (s.customerPhone.isNotEmpty) s.customerPhone,
                      if (s.customerId.isNotEmpty) s.newCustomer ? 'New customer' : 'Existing customer',
                    ].join(' · ')),
                  ),
                ),
              if (s.delivery)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.local_shipping_outlined),
                    title: Text(s.deliveryCharge > 0 ? 'Home delivery · charge ${money(s.deliveryCharge)}' : 'Home delivery'),
                    subtitle: Text(s.deliveryAddress.isEmpty ? 'No address' : s.deliveryAddress),
                  ),
                ),
              if (s.discountAmount > 0)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.percent),
                    title: Text('Discount ${s.discountIsAmount ? '(goodwill)' : s.discountLabel} · −${money(s.discountAmount)}'),
                    subtitle: Text('Before discount ${money(s.subtotal)}'),
                  ),
                ),
              if (s.isReserved)
                Card(
                  color: scheme.secondaryContainer,
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.bookmark_added_outlined),
                    title: Text('Reserved – ${money(s.net)} of stock held'),
                    subtitle: const Text('No money taken. "Return items" puts the stock back.'),
                  ),
                ),
              if (s.method == PayMethod.credit)
                Card(
                  color: scheme.tertiaryContainer,
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.schedule),
                    title: Text('On credit – ${money(s.creditDue)} owed'),
                    subtitle: const Text('The customer pays later.'),
                  ),
                ),
              Text([
                if (t != null) '${formatDate(t)} ${two(t.hour)}:${two(t.minute)}',
                if (s.createdByName.isNotEmpty) 'Served by ${s.createdByName}',
                if (s.method == PayMethod.split) 'Card ${money(s.cardAmount)} + cash ${money(s.cashAmount)}',
                if (s.received != null) 'Cash received ${money(s.received!)}',
                if (s.change != null) 'Change ${money(s.change!)}',
              ].join(' · ')),
              if (s.note.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 6), child: Text('Note: ${s.note}')),
              SectionTitle('Items'),
              for (final l in s.lines)
                Card(
                  margin: const EdgeInsets.only(bottom: 6),
                  child: ListTile(
                    title: Text(l.name),
                    subtitle: Text([
                      [l.companyName, l.storeName].where((x) => x.isNotEmpty).join(' · '),
                      '${l.qty} × ${money(l.unitPrice)}${l.originalPrice != null ? ' (price changed, normally ${money(l.originalPrice!)})' : ''}',
                      if (l.batches.isNotEmpty)
                        'Batch ${l.batches.map((b) => '${b.label}${l.batches.length > 1 ? ' ×${b.qty}' : ''}').join(', ')}',
                      if (l.refundedQty > 0) '${l.refundedQty} refunded',
                    ].where((x) => x.isNotEmpty).join('\n')),
                    isThreeLine: true,
                    trailing: Text(money(l.total), style: const TextStyle(fontWeight: FontWeight.w700)),
                  ),
                ),
              if (s.refunds.isNotEmpty) ...[
                SectionTitle('Refunds'),
                for (final r in s.refunds)
                  Card(
                    color: scheme.errorContainer.withValues(alpha: 0.5),
                    margin: const EdgeInsets.only(bottom: 6),
                    child: ListTile(
                      leading: const Icon(Icons.undo),
                      title: Text('−${money(r.total)} · ${r.units} ${r.units == 1 ? 'item' : 'items'} · ${payMethodLabel(r.method)}'),
                      subtitle: Text([
                        if (r.at != null) '${formatDate(r.at)} ${two(r.at!.hour)}:${two(r.at!.minute)}',
                        if (r.byName.isNotEmpty) r.byName,
                        if (r.reason.isNotEmpty) r.reason,
                      ].join(' · ')),
                    ),
                  ),
              ],
              const SizedBox(height: 16),
              if (isAdmin && !s.fullyRefunded)
                OutlinedButton.icon(
                  onPressed: () async {
                    final done = await showModalBottomSheet<bool>(
                      context: context,
                      isScrollControlled: true,
                      useSafeArea: true,
                      builder: (_) => _RefundSheet(sale: s),
                    );
                    if (done == true && context.mounted) showMessage(context, 'Refund saved – stock added back');
                  },
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  icon: const Icon(Icons.undo),
                  label: Text(s.isReserved ? 'Return reserved items' : 'Refund items'),
                ),
              if (!isAdmin && !s.fullyRefunded)
                Text('Refunds are done by an admin.', style: TextStyle(color: scheme.onSurfaceVariant)),
            ],
          ),
        );
      },
    );
  }
}

class _RefundSheet extends StatefulWidget {
  final Sale sale;
  const _RefundSheet({required this.sale});

  @override
  State<_RefundSheet> createState() => _RefundSheetState();
}

class _RefundSheetState extends State<_RefundSheet> {
  late final List<int> _qty = [for (final _ in widget.sale.lines) 0];
  PayMethod _method = PayMethod.cash;
  final _reason = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // Refund the same way it was paid (card + cash refunds default to cash).
    _method = switch (widget.sale.method) {
      PayMethod.card => PayMethod.card,
      PayMethod.credit => PayMethod.credit,
      PayMethod.reserved => PayMethod.reserved, // returning held stock: no money back
      _ => PayMethod.cash,
    };
  }

  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  double get _total {
    var t = 0.0;
    for (var i = 0; i < _qty.length; i++) {
      t += _qty[i] * widget.sale.paidUnitPrice(widget.sale.lines[i]);
    }
    return t;
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    try {
      await Pos.refund(
        widget.sale,
        qtyByLine: {for (var i = 0; i < _qty.length; i++) if (_qty[i] > 0) i: _qty[i]},
        method: _method,
        reason: _reason.text.trim(),
      );
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        showError(context, e);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final lines = widget.sale.lines;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text('Refund – ${widget.sale.number}', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 4),
          const Text('Choose how many of each item come back. Their stock is added back to the same storage unit.'),
          const SizedBox(height: 12),
          for (var i = 0; i < lines.length; i++)
            if (lines[i].refundable > 0)
              Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(lines[i].name, maxLines: 2, overflow: TextOverflow.ellipsis),
                    Text('${money(widget.sale.paidUnitPrice(lines[i]))} each · up to ${lines[i].refundable}',
                        style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 12)),
                  ]),
                ),
                IconButton(
                  icon: const Icon(Icons.remove_circle_outline),
                  onPressed: _qty[i] > 0 ? () => setState(() => _qty[i]--) : null,
                ),
                Text('${_qty[i]}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                IconButton(
                  icon: const Icon(Icons.add_circle_outline),
                  onPressed: _qty[i] < lines[i].refundable
                      ? () {
                          HapticFeedback.selectionClick();
                          setState(() => _qty[i]++);
                        }
                      : null,
                ),
              ]),
          const SizedBox(height: 12),
          if (widget.sale.isReserved)
            const Text('Reserved stock coming back – no money is paid out.', textAlign: TextAlign.center)
          else
            SegmentedButton<PayMethod>(
              segments: const [
                ButtonSegment(value: PayMethod.cash, label: Text('Cash')),
                ButtonSegment(value: PayMethod.card, label: Text('Card')),
                ButtonSegment(value: PayMethod.credit, label: Text('Credit')),
              ],
              selected: {_method},
              onSelectionChanged: _busy ? null : (v) => setState(() => _method = v.first),
            ),
          const SizedBox(height: 12),
          TextField(controller: _reason, decoration: const InputDecoration(labelText: 'Reason (optional)')),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _busy || _total <= 0 ? null : _save,
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            icon: const Icon(Icons.undo),
            label: Text(_busy
                ? 'Saving…'
                : (widget.sale.isReserved ? 'Return items (${money(_total)} of stock)' : 'Refund ${money(_total)}')),
          ),
          if (_method == PayMethod.card)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('Do the card refund on the card machine as well.', textAlign: TextAlign.center),
            ),
        ]),
      ),
    );
  }
}
