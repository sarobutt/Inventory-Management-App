import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../auth.dart';
import '../data.dart';
import '../export.dart';
import '../pos.dart';
import '../product_photo.dart';
import '../receipt.dart';
import '../widgets.dart';
import 'sales_screen.dart';
import 'scanner_screen.dart';

/// The till: find products (search or scan) in the Display Stores, build a basket,
/// take payment (cash / card / other – card is done on the card machine by hand),
/// and the stock comes off straight away.
class PosScreen extends StatefulWidget {
  const PosScreen({super.key});

  @override
  State<PosScreen> createState() => _PosScreenState();
}

class _PosScreenState extends State<PosScreen> {
  late final Stream<List<Store>> _stores = Db.watchStores();
  late final Stream<List<Company>> _companies = Db.watchCompanies();
  late final Stream<List<Product>> _products = Db.watchProducts();

  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  String _q = '';
  final List<CartLine> _cart = [];

  // Latest data, for scanning and stock checks.
  Map<String, Store> _storeById = {};
  Map<String, String> _companyName = {};
  List<Product> _sellable = const [];
  Map<String, Product> _live = {};

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  double get _total => _cart.fold(0, (a, l) => a + l.total);
  int get _units => _cart.fold(0, (a, l) => a + l.qty);

  int _stockOf(Product p) => _live[p.id]?.quantity ?? p.quantity;

  void _add(Product p, {required bool isAdmin}) {
    final price = p.prices.retail;
    if (price == null && !isAdmin) {
      showMessage(context, '"${p.name}" has no retail price yet – ask an admin to set it.');
      return;
    }
    final stock = _stockOf(p);
    final i = _cart.indexWhere((l) => l.product.id == p.id);
    final inCart = i >= 0 ? _cart[i].qty : 0;
    if (inCart + 1 > stock) {
      showMessage(context, stock <= 0 ? '"${p.name}" is out of stock.' : 'Only $stock of "${p.name}" in stock.');
      return;
    }
    HapticFeedback.selectionClick();
    setState(() {
      if (i >= 0) {
        _cart[i].qty++;
      } else {
        _cart.add(CartLine(
          p,
          storeName: _storeById[p.storeId]?.name ?? '',
          companyName: _companyName[p.companyId] ?? '',
          unitPrice: price ?? 0,
        ));
      }
      _searchCtrl.clear();
      _q = '';
    });
    // On a computer: ready for the next item (a USB barcode scanner types into this box).
    if (kIsWeb) _searchFocus.requestFocus();
  }

  /// Enter in the search box: a barcode scanner (or typing a barcode) adds the product.
  void _submitSearch(List<Product> hits, {required bool isAdmin}) {
    final text = _searchCtrl.text.trim();
    if (text.isEmpty) return;
    if (hits.length == 1) {
      _add(hits.first, isAdmin: isAdmin);
      return;
    }
    final exact = _sellable.where((p) => sameBarcode(p.sku, text)).toList();
    if (exact.isNotEmpty) {
      exact.sort((a, b) => _stockOf(b).compareTo(_stockOf(a)));
      _add(exact.first, isAdmin: isAdmin);
    } else if (hits.isEmpty) {
      showMessage(context, '"$text" is not in a Display Store.');
      if (kIsWeb) _searchFocus.requestFocus();
    }
  }

  Future<void> _scan({required bool isAdmin}) async {
    final code = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const ScannerScreen()));
    if (code == null || !mounted) return;
    final matches = _sellable.where((p) => sameBarcode(p.sku, code)).toList();
    if (matches.isEmpty) {
      showMessage(context, 'Barcode $code is not in a Display Store.');
      return;
    }
    // Prefer one that still has stock.
    matches.sort((a, b) => _stockOf(b).compareTo(_stockOf(a)));
    _add(matches.first, isAdmin: isAdmin);
  }

  Future<void> _editLine(CartLine l, {required bool isAdmin}) async {
    final qtyCtrl = TextEditingController(text: '${l.qty}');
    final priceCtrl = TextEditingController(text: l.unitPrice.toStringAsFixed(2));
    final stock = _stockOf(l.product);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l.product.name),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: qtyCtrl,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(labelText: 'Quantity', helperText: '$stock in stock'),
          ),
          if (isAdmin) ...[
            const SizedBox(height: 12),
            TextField(
              controller: priceCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Unit price (QAR)', helperText: 'Admins can change the price'),
            ),
          ],
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('OK')),
        ],
      ),
    );
    final qtyText = qtyCtrl.text;
    final priceText = priceCtrl.text;
    if (ok != true || !mounted) return;
    final q = int.tryParse(qtyText.trim()) ?? l.qty;
    final price = isAdmin ? (parseMoney(priceText) ?? l.unitPrice) : l.unitPrice;
    if (q > stock) {
      showMessage(context, 'Only $stock of "${l.product.name}" in stock.');
      return;
    }
    setState(() {
      if (q <= 0) {
        _cart.remove(l);
      } else {
        l.qty = q;
        l.unitPrice = price < 0 ? 0 : price;
      }
    });
  }

  Future<void> _checkout() async {
    if (_cart.isEmpty) return;
    // Re-check against the latest stock on screen (the sale itself checks the live stock too).
    for (final l in _cart) {
      final stock = _stockOf(l.product);
      if (l.qty > stock) {
        showMessage(context, stock <= 0 ? '"${l.product.name}" is out of stock.' : 'Only $stock of "${l.product.name}" left.');
        return;
      }
    }
    final sale = await showModalBottomSheet<Sale>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _PaymentSheet(cart: List.of(_cart), total: _total),
    );
    if (sale == null || !mounted) return;
    setState(() => _cart.clear());
    await showReceiptActions(context, sale, title: 'Sale complete');
  }

  @override
  Widget build(BuildContext context) {
    final isAdmin = Session.isAdmin(context);
    final scheme = Theme.of(context).colorScheme;

    return StreamBuilder<List<Store>>(
      stream: _stores,
      builder: (context, storeSnap) => StreamBuilder<List<Company>>(
        stream: _companies,
        builder: (context, companySnap) => StreamBuilder<List<Product>>(
          stream: _products,
          builder: (context, productSnap) {
            final err = storeSnap.error ?? companySnap.error ?? productSnap.error;
            if (err != null) return Scaffold(appBar: AppBar(title: const Text('Point of sale')), body: ErrorState(err));
            final stores = storeSnap.data;
            final products = productSnap.data;
            if (stores == null || products == null) {
              return Scaffold(appBar: AppBar(title: const Text('Point of sale')), body: const Loading());
            }
            _storeById = {for (final s in stores) s.id: s};
            _companyName = {for (final c in companySnap.data ?? const <Company>[]) c.id: c.name};
            final display = {for (final s in stores) if (isDisplayStore(s.name)) s.id};
            _sellable = products.where((p) => display.contains(p.storeId)).toList();
            _live = {for (final p in products) p.id: p};

            final q = _q.trim();
            List<Product> hits = const [];
            if (q.isNotEmpty) {
              hits = _sellable.where((p) => sameBarcode(p.sku, q)).toList();
              if (hits.isEmpty) hits = _sellable.where((p) => productMatches(p.name, p.sku, q)).toList();
              hits.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
            }

            return Scaffold(
              appBar: AppBar(
                title: const Text('Point of sale'),
                actions: [
                  IconButton(
                    tooltip: 'Sales & refunds',
                    icon: const Icon(Icons.receipt_long_outlined),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SalesScreen())),
                  ),
                  if (_cart.isNotEmpty)
                    IconButton(
                      tooltip: 'Clear basket',
                      icon: const Icon(Icons.remove_shopping_cart_outlined),
                      onPressed: () => setState(_cart.clear),
                    ),
                ],
              ),
              body: ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                children: [
                  if (display.isEmpty)
                    Card(
                      color: scheme.errorContainer,
                      child: const Padding(
                        padding: EdgeInsets.all(14),
                        child: Text('No Display Store found. The till sells from storage units whose name '
                            'contains "Display" (e.g. "Display Unit").'),
                      ),
                    ),
                  Row(children: [
                    Expanded(
                      child: TextField(
                        controller: _searchCtrl,
                        focusNode: _searchFocus,
                        autofocus: kIsWeb, // on a computer, ready for the barcode scanner
                        textInputAction: TextInputAction.search,
                        decoration: InputDecoration(
                          hintText: 'Search product or scan barcode',
                          prefixIcon: const Icon(Icons.search),
                          suffixIcon: _q.isEmpty
                              ? null
                              : IconButton(
                                  icon: const Icon(Icons.clear),
                                  onPressed: () => setState(() {
                                    _searchCtrl.clear();
                                    _q = '';
                                  }),
                                ),
                        ),
                        onChanged: (v) => setState(() => _q = v),
                        onSubmitted: (_) => _submitSearch(hits, isAdmin: isAdmin),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(
                      tooltip: 'Scan barcode',
                      iconSize: 28,
                      onPressed: () => _scan(isAdmin: isAdmin),
                      icon: const Icon(Icons.qr_code_scanner),
                    ),
                  ]),
                  if (q.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    if (hits.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(12),
                        child: Text('No product in a Display Store matches.'),
                      ),
                    for (final p in hits.take(25))
                      Card(
                        margin: const EdgeInsets.only(bottom: 6),
                        child: ListTile(
                          leading: ProductThumb(p, size: 44),
                          title: Text(p.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                          subtitle: Text([
                            _companyName[p.companyId] ?? '',
                            if (p.sku.isNotEmpty) p.sku,
                            '${_stockOf(p)} in stock',
                          ].where((t) => t.isNotEmpty).join(' · ')),
                          trailing: Text(
                            p.prices.retail == null ? 'No price' : money(p.prices.retail!),
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          enabled: _stockOf(p) > 0,
                          onTap: () => _add(p, isAdmin: isAdmin),
                        ),
                      ),
                  ],
                  SectionTitle('Basket ($_units ${_units == 1 ? 'item' : 'items'})'),
                  if (_cart.isEmpty)
                    const EmptyState(
                      icon: Icons.shopping_basket_outlined,
                      title: 'Basket is empty',
                      hint: 'Scan a barcode or search for a product to add it.',
                    ),
                  for (final l in _cart)
                    Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
                        child: Row(children: [
                          ProductThumb(l.product, size: 44),
                          const SizedBox(width: 10),
                          Expanded(
                            child: InkWell(
                              onTap: () => _editLine(l, isAdmin: isAdmin),
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text(l.product.name, maxLines: 2, overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontWeight: FontWeight.w600)),
                                Text('${money(l.unitPrice)} each · ${money(l.total)}',
                                    style: TextStyle(color: scheme.onSurfaceVariant)),
                              ]),
                            ),
                          ),
                          IconButton(
                            tooltip: 'One less',
                            icon: const Icon(Icons.remove_circle_outline),
                            onPressed: () => setState(() {
                              if (l.qty <= 1) {
                                _cart.remove(l);
                              } else {
                                l.qty--;
                              }
                            }),
                          ),
                          Text('${l.qty}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                          IconButton(
                            tooltip: 'One more',
                            icon: const Icon(Icons.add_circle_outline),
                            onPressed: () => _add(l.product, isAdmin: isAdmin),
                          ),
                        ]),
                      ),
                    ),
                ],
              ),
              bottomNavigationBar: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: FilledButton(
                    onPressed: _cart.isEmpty ? null : _checkout,
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
                    child: Text(
                      _cart.isEmpty ? 'Add products to sell' : 'Charge ${money(_total)}',
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Choose how the customer pays, then complete the sale.
class _PaymentSheet extends StatefulWidget {
  final List<CartLine> cart;
  final double total;
  const _PaymentSheet({required this.cart, required this.total});

  @override
  State<_PaymentSheet> createState() => _PaymentSheetState();
}

class _PaymentSheetState extends State<_PaymentSheet> {
  PayMethod _method = PayMethod.cash;
  final _received = TextEditingController();
  final _note = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _received.dispose();
    _note.dispose();
    super.dispose();
  }

  double? get _receivedValue => parseMoney(_received.text);

  Future<void> _complete() async {
    final received = _method == PayMethod.cash ? (_receivedValue ?? widget.total) : null;
    if (received != null && received + 0.001 < widget.total) {
      showMessage(context, 'Cash received is less than ${money(widget.total)}.');
      return;
    }
    setState(() => _busy = true);
    try {
      final sale = await Pos.completeSale(
        cart: widget.cart,
        method: _method,
        received: received,
        note: _note.text.trim(),
      );
      if (mounted) Navigator.pop(context, sale);
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        showError(context, e);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.total;
    final received = _receivedValue;
    final change = received == null ? null : received - total;
    // Handy cash amounts: exact, and the next round notes.
    final quick = <double>{
      total,
      for (final step in [10, 50, 100, 500]) ((total / step).ceil() * step).toDouble(),
    }.where((v) => v >= total).toList()
      ..sort();

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text('Total ${money(total)}',
              textAlign: TextAlign.center, style: Theme.of(context).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 16),
          SegmentedButton<PayMethod>(
            segments: const [
              ButtonSegment(value: PayMethod.cash, label: Text('Cash'), icon: Icon(Icons.payments_outlined)),
              ButtonSegment(value: PayMethod.card, label: Text('Card'), icon: Icon(Icons.credit_card)),
              ButtonSegment(value: PayMethod.other, label: Text('Other'), icon: Icon(Icons.more_horiz)),
            ],
            selected: {_method},
            onSelectionChanged: _busy ? null : (s) => setState(() => _method = s.first),
          ),
          const SizedBox(height: 16),
          if (_method == PayMethod.cash) ...[
            TextField(
              controller: _received,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Cash received (QAR)', hintText: 'Leave empty if exact'),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 4, children: [
              for (final v in quick)
                ActionChip(
                  label: Text(money(v)),
                  onPressed: () => setState(() => _received.text = v.toStringAsFixed(2)),
                ),
            ]),
            if (change != null) ...[
              const SizedBox(height: 12),
              Text(
                change < 0 ? 'Short by ${money(-change)}' : 'Change ${money(change)}',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  color: change < 0 ? Theme.of(context).colorScheme.error : null,
                ),
              ),
            ],
          ] else
            Text(
              _method == PayMethod.card
                  ? 'Take the card payment on the card machine, then complete the sale here.'
                  : 'Record the payment here once it has been received.',
              textAlign: TextAlign.center,
            ),
          const SizedBox(height: 12),
          TextField(controller: _note, decoration: const InputDecoration(labelText: 'Note (optional)')),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _busy ? null : _complete,
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
            icon: _busy
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.check),
            label: Text(_busy ? 'Saving…' : 'Complete sale', style: const TextStyle(fontSize: 18)),
          ),
        ]),
      ),
    );
  }
}

/// After a sale (or from the sales list): print / share / save the receipt.
Future<void> showReceiptActions(BuildContext context, Sale sale, {String title = 'Receipt'}) async {
  final printIt = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      icon: const Icon(Icons.check_circle, size: 48),
      title: Text(title),
      content: Text('${sale.number}\n${money(sale.total)} · ${payMethodLabel(sale.method)}'
          '${sale.change != null && sale.change! > 0 ? '\nChange ${money(sale.change!)}' : ''}'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('New sale')),
        FilledButton.icon(
          onPressed: () => Navigator.pop(ctx, true),
          icon: const Icon(Icons.receipt_outlined),
          label: const Text('Receipt'),
        ),
      ],
    ),
  );
  if (printIt == true && context.mounted) {
    await showExportSheet(
      context,
      title: 'Receipt ${sale.number}',
      fileBaseName: 'Receipt_${sale.number}',
      pdf: () => buildReceiptPdf(sale),
    );
  }
}
