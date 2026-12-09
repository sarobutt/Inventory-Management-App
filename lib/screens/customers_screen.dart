import 'package:flutter/material.dart';

import '../auth.dart';
import '../customers.dart';
import '../data.dart';
import '../pos.dart';
import '../report.dart';
import '../widgets.dart';
import 'sales_screen.dart';

/// Customers saved from the till (by phone number): visits, money spent, their sales.
class CustomersScreen extends StatefulWidget {
  const CustomersScreen({super.key});

  @override
  State<CustomersScreen> createState() => _CustomersScreenState();
}

class _CustomersScreenState extends State<CustomersScreen> {
  late final Stream<List<Customer>> _customers = Customers.watchAll();
  String _q = '';
  bool _importing = false;

  TableData _table(List<Customer> list) => TableData(
        title: 'Customers',
        headers: const ['Name', 'Phone', 'Visits', 'Total spent', 'First visit', 'Last visit'],
        rows: [
          for (final c in list)
            [c.name, c.phone, count(c.visits), money(c.totalSpent), formatDate(c.firstVisitAt), formatDate(c.lastVisitAt)],
        ],
        numericColumns: const {2, 3},
      );

  Future<void> _import() async {
    setState(() => _importing = true);
    try {
      final n = await Customers.importFromPastSales();
      if (mounted) showMessage(context, n == 0 ? 'No new customers in past sales' : '$n customers added from past sales');
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isAdmin = Session.isAdmin(context);
    return StreamBuilder<List<Customer>>(
      stream: _customers,
      builder: (context, snap) {
        final all = snap.data;
        final q = _q.trim().toLowerCase();
        final digits = phoneKey(_q);
        final list = all == null
            ? null
            : [
                for (final c in all)
                  if (q.isEmpty ||
                      c.name.toLowerCase().contains(q) ||
                      (digits.isNotEmpty && c.id.contains(digits)) ||
                      c.phone.contains(q))
                    c,
              ];
        return Scaffold(
          appBar: AppBar(
            title: const Text('Customers'),
            actions: [
              IconButton(
                tooltip: 'Share or save (PDF, PNG, Excel)',
                icon: const Icon(Icons.ios_share),
                onPressed: list == null || list.isEmpty ? null : () => exportTable(context, _table(list)),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              TextField(
                decoration: const InputDecoration(
                  hintText: 'Search name or phone number',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: (v) => setState(() => _q = v),
              ),
              const SizedBox(height: 12),
              if (snap.hasError)
                ErrorState(snap.error!)
              else if (list == null)
                const Loading()
              else ...[
                StatsRow([
                  ('Customers', count(all!.length)),
                  ('Visits', count(all.fold<int>(0, (a, c) => a + c.visits))),
                  ('Spent', money(all.fold<double>(0, (a, c) => a + c.totalSpent))),
                ]),
                if (isAdmin)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: OutlinedButton.icon(
                      onPressed: _importing ? null : _import,
                      icon: _importing
                          ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.history),
                      label: const Text('Add customers from past sales'),
                    ),
                  ),
                SectionTitle('${list.length} ${list.length == 1 ? 'customer' : 'customers'}'),
                if (list.isEmpty)
                  const EmptyState(
                    icon: Icons.people_outline,
                    title: 'No customers yet',
                    hint: 'Customers are saved when a phone number is entered at the till.',
                  ),
                for (final c in list)
                  Card(
                    margin: const EdgeInsets.only(bottom: 6),
                    child: ListTile(
                      leading: CircleAvatar(child: Text(c.name.isEmpty ? '?' : c.name.trim()[0].toUpperCase())),
                      title: Text(c.name.isEmpty ? 'No name' : c.name),
                      subtitle: Text('${c.phone} · ${c.visits} visit${c.visits == 1 ? '' : 's'}'
                          '${c.lastVisitAt == null ? '' : ' · last ${formatDate(c.lastVisitAt)}'}'),
                      trailing: Text(money(c.totalSpent), style: const TextStyle(fontWeight: FontWeight.w700)),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => CustomerDetailScreen(customer: c)),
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

/// One customer: details and every till sale made with their phone number.
class CustomerDetailScreen extends StatefulWidget {
  final Customer customer;
  const CustomerDetailScreen({super.key, required this.customer});

  @override
  State<CustomerDetailScreen> createState() => _CustomerDetailScreenState();
}

class _CustomerDetailScreenState extends State<CustomerDetailScreen> {
  late Future<List<Sale>> _sales = _load();
  late String _name = widget.customer.name;

  Future<List<Sale>> _load() async {
    final snap = await Pos.col.where('customerId', isEqualTo: widget.customer.id).limit(300).get();
    final list = snap.docs.map(Sale.fromDoc).toList()
      ..sort((a, b) => (b.createdAt ?? DateTime(0)).compareTo(a.createdAt ?? DateTime(0)));
    return list;
  }

  Future<void> _rename() async {
    final ctrl = TextEditingController(text: _name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Customer name'),
        content: TextField(controller: ctrl, autofocus: true, textCapitalization: TextCapitalization.words),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await Customers.rename(widget.customer.id, ctrl.text);
      setState(() => _name = ctrl.text.trim());
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.customer;
    String two(int n) => n.toString().padLeft(2, '0');
    return Scaffold(
      appBar: AppBar(
        title: Text(_name.isEmpty ? c.phone : _name),
        actions: [IconButton(tooltip: 'Change name', icon: const Icon(Icons.edit_outlined), onPressed: _rename)],
      ),
      body: FutureBuilder<List<Sale>>(
        future: _sales,
        builder: (context, snap) {
          final sales = snap.data;
          return RefreshIndicator(
            onRefresh: () async => setState(() => _sales = _load()),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.phone_outlined),
                  title: Text(c.phone),
                  subtitle: Text('Customer since ${formatDate(c.firstVisitAt)}'),
                ),
                StatsRow([
                  ('Visits', count(c.visits)),
                  ('Total spent', money(c.totalSpent)),
                  ('Last visit', formatDate(c.lastVisitAt)),
                ]),
                const SectionTitle('Sales'),
                if (snap.hasError)
                  ErrorState(snap.error!)
                else if (sales == null)
                  const Loading()
                else if (sales.isEmpty)
                  const EmptyState(icon: Icons.receipt_long_outlined, title: 'No sales found')
                else
                  for (final s in sales)
                    Card(
                      margin: const EdgeInsets.only(bottom: 6),
                      child: ListTile(
                        title: Text('${money(s.total)} · ${s.units} item${s.units == 1 ? '' : 's'} · ${payMethodLabel(s.method)}'),
                        subtitle: Text([
                          s.number,
                          if (s.createdAt != null)
                            '${formatDate(s.createdAt)} ${two(s.createdAt!.hour)}:${two(s.createdAt!.minute)}',
                          if (s.refundedTotal > 0) s.statusLabel,
                        ].join(' · ')),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(builder: (_) => SaleDetailScreen(saleId: s.id)),
                        ),
                      ),
                    ),
              ],
            ),
          );
        },
      ),
    );
  }
}
