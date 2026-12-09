import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../auth.dart';
import '../customers.dart';
import '../data.dart';
import '../export.dart';
import '../pos.dart';
import '../product_photo.dart';
import '../receipt.dart';
import '../widgets.dart';
import 'customers_screen.dart';
import 'find_document.dart';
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
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// A USB / Bluetooth barcode scanner "types" the barcode and presses Enter. If the search
  /// box isn't focused at that moment (e.g. right after a sale), catch the keys here and
  /// send them to the search box, so the next scan always works without refreshing.
  bool _onKey(KeyEvent e) {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return false; // a dialog/sheet is open
    if (_searchFocus.hasFocus) return false; // the search box gets it anyway
    final focused = FocusManager.instance.primaryFocus?.context?.widget;
    if (focused is EditableText) return false; // typing in another box
    if (e is! KeyDownEvent) return false;
    final ch = e.character;
    if (ch == null || ch.isEmpty || ch.codeUnitAt(0) < 32) return false;
    _searchCtrl.text = _searchCtrl.text + ch;
    _searchCtrl.selection = TextSelection.collapsed(offset: _searchCtrl.text.length);
    setState(() => _q = _searchCtrl.text);
    _searchFocus.requestFocus(); // Enter then goes to the search box and adds the item
    return true;
  }

  void _readyForNext() {
    if (!mounted) return;
    setState(() {
      _searchCtrl.clear();
      _q = '';
    });
    if (kIsWeb) _searchFocus.requestFocus();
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
    // A receipt's barcode scanned at the till: open that sale (reprint / refund).
    if (looksLikeReceiptNumber(text)) {
      setState(() {
        _searchCtrl.clear();
        _q = '';
      });
      openDocumentByNumber(context, text);
      return;
    }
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
    if (code == null || !mounted) {
      _readyForNext();
      return;
    }
    if (looksLikeReceiptNumber(code)) {
      await openDocumentByNumber(context, code); // a receipt: open the sale
      return;
    }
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
    final canPrice = isAdmin || AppSettings.staffCanChangePrice;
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
          if (canPrice) ...[
            const SizedBox(height: 12),
            TextField(
              controller: priceCtrl,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: 'Price for this customer (QAR, each)',
                helperText: 'Normal price ${money(l.originalPrice)}',
                prefixText: 'QAR ',
              ),
            ),
          ] else
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: Text('Only an admin can change the price.'),
            ),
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
    final price = canPrice ? (parseMoney(priceText) ?? l.unitPrice) : l.unitPrice;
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
    if (sale == null || !mounted) {
      _readyForNext();
      return;
    }
    setState(() => _cart.clear());
    await showReceiptActions(context, sale, title: 'Sale complete');
    if (!mounted) return;
    // Start the next sale on a completely fresh till screen (new scanner, empty basket,
    // latest stock) – like refreshing, but without reloading the whole website.
    Navigator.pushReplacement(
      context,
      PageRouteBuilder(
        pageBuilder: (_, __, ___) => const PosScreen(),
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
      ),
    );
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
                    tooltip: 'Customers',
                    icon: const Icon(Icons.people_outline),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CustomersScreen())),
                  ),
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
                                Row(children: [
                                  if (l.priceChanged) ...[
                                    Text(money(l.originalPrice),
                                        style: TextStyle(
                                          color: scheme.onSurfaceVariant,
                                          decoration: TextDecoration.lineThrough,
                                        )),
                                    const SizedBox(width: 6),
                                  ],
                                  Flexible(
                                    child: Text('${money(l.unitPrice)} each · ${money(l.total)}',
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: l.priceChanged ? scheme.primary : scheme.onSurfaceVariant,
                                          fontWeight: l.priceChanged ? FontWeight.w600 : null,
                                        )),
                                  ),
                                  if (isAdmin || AppSettings.staffCanChangePrice) ...[
                                    const SizedBox(width: 4),
                                    Icon(Icons.edit_outlined, size: 14, color: scheme.onSurfaceVariant),
                                  ],
                                ]),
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

/// Customer details (optional), how the customer pays, then complete the sale.
class _PaymentSheet extends StatefulWidget {
  final List<CartLine> cart;
  final double total;
  const _PaymentSheet({required this.cart, required this.total});

  @override
  State<_PaymentSheet> createState() => _PaymentSheetState();
}

String _fmtPct(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

class _PaymentSheetState extends State<_PaymentSheet> {
  PayMethod _method = PayMethod.cash;
  bool _delivery = false;
  double _discount = 0; // percent
  final _address = TextEditingController();
  final _deliveryCharge = TextEditingController();
  final _customDiscount = TextEditingController();
  bool _customDiscountOn = false;
  final _amountDiscount = TextEditingController();
  bool _amountOn = false; // fixed goodwill amount in QAR instead of a percentage
  final _name = TextEditingController();
  final _phone = TextEditingController();
  // Customer lookup by phone number (existing / new).
  Timer? _lookupTimer;
  String _lookedUpKey = '';
  Customer? _customer;
  bool _lookingUp = false;
  final _received = TextEditingController();
  final _cardPart = TextEditingController();
  final _note = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _lookupTimer?.cancel();
    _name.dispose();
    _phone.dispose();
    _address.dispose();
    _deliveryCharge.dispose();
    _customDiscount.dispose();
    _amountDiscount.dispose();
    _received.dispose();
    _cardPart.dispose();
    _note.dispose();
    super.dispose();
  }

  /// Basket total after the discount.
  double get _fixedDiscount => (parseMoney(_amountDiscount.text) ?? 0).clamp(0, widget.total).toDouble();

  double get _discountValue => _amountOn
      ? double.parse(_fixedDiscount.toStringAsFixed(2))
      : double.parse((widget.total * _discount / 100).toStringAsFixed(2));

  double get _charge => _delivery ? double.parse((parseMoney(_deliveryCharge.text) ?? 0).clamp(0, 1e9).toStringAsFixed(2)) : 0;

  /// Items after the discount, plus the delivery charge.
  double get _total => widget.total - _discountValue + _charge;

  double? get _receivedValue => parseMoney(_received.text);

  void _onPhoneChanged(String v) {
    setState(() {});
    _lookupTimer?.cancel();
    final key = phoneKey(v);
    if (key.isEmpty) {
      setState(() {
        _customer = null;
        _lookedUpKey = '';
      });
      return;
    }
    if (key == _lookedUpKey) return;
    _lookupTimer = Timer(const Duration(milliseconds: 450), () async {
      setState(() => _lookingUp = true);
      Customer? c;
      try {
        c = await Customers.findByPhone(key);
      } catch (_) {
        c = null;
      }
      if (!mounted || phoneKey(_phone.text) != key) return;
      setState(() {
        _lookingUp = false;
        _lookedUpKey = key;
        _customer = c;
        if (c != null && c.name.isNotEmpty && _name.text.trim().isEmpty) _name.text = c.name;
      });
    });
  }
  double get _cardValue => parseMoney(_cardPart.text) ?? 0;

  /// Cash the customer has to hand over (all of it for cash, the rest for card + cash).
  double get _cashToPay => switch (_method) {
        PayMethod.cash => _total,
        PayMethod.split => (_total - _cardValue).clamp(0, _total).toDouble(),
        _ => 0.0,
      };

  Future<void> _complete() async {
    final total = _total;
    if (_delivery && (_name.text.trim().isEmpty || _phone.text.trim().isEmpty || _address.text.trim().isEmpty)) {
      showMessage(context, 'For a delivery, enter the customer\'s name, phone number and address.');
      return;
    }
    if ((_method == PayMethod.credit || _method == PayMethod.reserved) &&
        (_name.text.trim().isEmpty || _phone.text.trim().isEmpty)) {
      showMessage(context, 'For a credit sale, enter the customer\'s name and phone number.');
      return;
    }
    if (_method == PayMethod.split && (_cardValue <= 0 || _cardValue >= total)) {
      showMessage(context, 'Enter the card amount (more than 0 and less than ${money(total)}).');
      return;
    }
    final cash = _cashToPay;
    final received = cash > 0 ? (_receivedValue ?? cash) : null;
    if (received != null && received + 0.001 < cash) {
      showMessage(context, 'Cash received is less than ${money(cash)}.');
      return;
    }
    setState(() => _busy = true);
    try {
      final sale = await Pos.completeSale(
        cart: widget.cart,
        method: _method,
        received: received,
        cardPart: _method == PayMethod.split ? _cardValue : 0,
        customerName: _name.text,
        customerPhone: _phone.text,
        discountPercent: _amountOn ? 0 : _discount,
        discountFixed: _amountOn && _fixedDiscount > 0 ? _fixedDiscount : null,
        delivery: _delivery,
        deliveryAddress: _address.text,
        deliveryCharge: _charge,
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
    final subtotal = widget.total;
    final total = _total;
    final scheme = Theme.of(context).colorScheme;
    final cash = _cashToPay;
    final received = _receivedValue;
    final change = received == null || cash <= 0 ? null : received - cash;
    // Handy cash amounts: exact, and the next round notes.
    final quick = cash <= 0
        ? <double>[]
        : (<double>{
            cash,
            for (final step in [10, 50, 100, 500]) ((cash / step).ceil() * step).toDouble(),
          }.where((v) => v >= cash).toList()
          ..sort());
    final needCustomer = _method == PayMethod.credit || _method == PayMethod.reserved || _delivery;
    final needWhy = _delivery
        ? 'Needed for delivery'
        : (_method == PayMethod.reserved ? 'Needed for reserved stock' : 'Needed for credit');

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text('Total ${money(total)}',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
          if (_charge > 0)
            Text('Includes delivery charge ${money(_charge)}',
                textAlign: TextAlign.center, style: TextStyle(color: scheme.onSurfaceVariant)),
          if (_discountValue > 0)
            Text(
              _amountOn
                  ? '${money(subtotal)} − ${money(_discountValue)} goodwill discount'
                  : '${money(subtotal)} − ${_fmtPct(_discount)}% discount (${money(subtotal - total)})',
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          const SizedBox(height: 16),

          // 0. In store or delivery
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('In store'), icon: Icon(Icons.storefront_outlined)),
              ButtonSegment(value: true, label: Text('Delivery'), icon: Icon(Icons.local_shipping_outlined)),
            ],
            selected: {_delivery},
            onSelectionChanged: _busy ? null : (v) => setState(() => _delivery = v.first),
          ),
          const SizedBox(height: 16),

          // 1. Customer (person or company)
          Text('Customer / company${needCustomer ? '' : ' (optional)'}', style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          TextField(
            controller: _phone,
            keyboardType: TextInputType.phone,
            decoration: InputDecoration(
              labelText: 'Phone number',
              prefixIcon: const Icon(Icons.phone_outlined),
              errorText: needCustomer && _phone.text.trim().isEmpty ? needWhy : null,
            ),
            onChanged: _onPhoneChanged,
          ),
          if (phoneKey(_phone.text).isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 4),
              child: _lookingUp || _lookedUpKey != phoneKey(_phone.text)
                  ? const Text('Checking customer…')
                  : (_customer != null
                      ? Row(children: [
                          Icon(Icons.verified_user_outlined, size: 18, color: scheme.primary),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Existing customer${_customer!.name.isEmpty ? '' : ' – ${_customer!.name}'} · '
                              '${_customer!.visits} visit${_customer!.visits == 1 ? '' : 's'}'
                              '${_customer!.lastVisitAt == null ? '' : ' · last ${formatDate(_customer!.lastVisitAt)}'}',
                              style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ])
                      : Row(children: [
                          Icon(Icons.person_add_alt, size: 18, color: scheme.onSurfaceVariant),
                          const SizedBox(width: 6),
                          const Expanded(child: Text('New customer – saved with this sale')),
                        ])),
            ),
          const SizedBox(height: 10),
          TextField(
            controller: _name,
            textCapitalization: TextCapitalization.words,
            decoration: InputDecoration(
              labelText: 'Customer or company name',
              prefixIcon: const Icon(Icons.person_outline),
              errorText: needCustomer && _name.text.trim().isEmpty ? needWhy : null,
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 10),
          if (_delivery) ...[
            const SizedBox(height: 10),
            TextField(
              controller: _address,
              minLines: 2,
              maxLines: 4,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(
                labelText: 'Delivery address',
                prefixIcon: const Icon(Icons.location_on_outlined),
                errorText: _address.text.trim().isEmpty ? 'Needed for delivery' : null,
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _deliveryCharge,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                labelText: 'Delivery charge (QAR)',
                hintText: '0 = free delivery',
                prefixIcon: Icon(Icons.local_shipping_outlined),
                prefixText: 'QAR ',
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 6),
            Wrap(spacing: 8, children: [
              for (final v in const [0, 10, 15, 20, 25, 30])
                ActionChip(
                  label: Text(v == 0 ? 'Free' : 'QAR $v'),
                  onPressed: () => setState(() => _deliveryCharge.text = v == 0 ? '' : '$v'),
                ),
            ]),
          ],
          const SizedBox(height: 18),

          // 2. Discount
          const Text('Discount', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final pct in const [0.0, 5.0, 10.0, 15.0, 20.0, 25.0, 50.0])
              ChoiceChip(
                label: Text(pct == 0 ? 'None' : '${_fmtPct(pct)}%'),
                selected: !_customDiscountOn && !_amountOn && _discount == pct,
                onSelected: _busy
                    ? null
                    : (_) => setState(() {
                          _customDiscountOn = false;
                          _amountOn = false;
                          _discount = pct;
                        }),
              ),
            ChoiceChip(
              label: const Text('Other %'),
              selected: _customDiscountOn,
              onSelected: _busy
                  ? null
                  : (_) => setState(() {
                        _amountOn = false;
                        _customDiscountOn = true;
                        _discount = (double.tryParse(_customDiscount.text.trim()) ?? 0).clamp(0, 100).toDouble();
                      }),
            ),
          ]),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: ChoiceChip(
              avatar: const Icon(Icons.volunteer_activism_outlined, size: 18),
              label: const Text('Amount (QAR) – goodwill'),
              selected: _amountOn,
              onSelected: _busy
                  ? null
                  : (_) => setState(() {
                        _amountOn = true;
                        _customDiscountOn = false;
                        _discount = 0;
                      }),
            ),
          ),
          if (_amountOn) ...[
            const SizedBox(height: 8),
            TextField(
              controller: _amountDiscount,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: 'Discount amount (QAR)',
                prefixText: 'QAR ',
                helperText: 'Up to ${money(subtotal)}',
                errorText: (parseMoney(_amountDiscount.text) ?? 0) > subtotal ? 'More than the total' : null,
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
          if (_customDiscountOn) ...[
            const SizedBox(height: 8),
            TextField(
              controller: _customDiscount,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Discount %', suffixText: '%'),
              onChanged: (v) => setState(() => _discount = (double.tryParse(v.trim()) ?? 0).clamp(0, 100).toDouble()),
            ),
          ],
          const SizedBox(height: 18),

          // 3. Payment
          const Text('Payment', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final m in tillPayMethods)
              ChoiceChip(
                avatar: Icon(switch (m) {
                  PayMethod.cash => Icons.payments_outlined,
                  PayMethod.card => Icons.credit_card,
                  PayMethod.credit => Icons.schedule,
                  PayMethod.split => Icons.call_split,
                  PayMethod.reserved => Icons.bookmark_added_outlined,
                  PayMethod.other => Icons.more_horiz,
                }, size: 18),
                label: Text(payMethodLabel(m)),
                selected: _method == m,
                onSelected: _busy ? null : (_) => setState(() => _method = m),
              ),
          ]),
          const SizedBox(height: 14),
          if (_method == PayMethod.split) ...[
            TextField(
              controller: _cardPart,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Paid by card (QAR)', prefixIcon: Icon(Icons.credit_card)),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 6),
            Text('Cash to pay: ${money(cash)}', style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 10),
          ],
          if (cash > 0) ...[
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
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: change < 0 ? scheme.error : null),
              ),
            ],
          ],
          if (_method == PayMethod.card || _method == PayMethod.split)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'Take ${money(_method == PayMethod.card ? total : _cardValue)} on the card machine, then complete the sale here.',
                textAlign: TextAlign.center,
              ),
            ),
          if (_method == PayMethod.credit)
            Text(
              'The customer pays later. ${money(total)} is recorded as owed by this customer.',
              textAlign: TextAlign.center,
            ),
          if (_method == PayMethod.reserved)
            Text(
              'The stock is held for this customer and taken off the Display Unit. No money is taken '
              '(${money(total)} worth reserved). Return it later from Sales & refunds to put the stock back.',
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
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${sale.number}\n${money(sale.total)} · ${payMethodLabel(sale.method)}'
              '${sale.change != null && sale.change! > 0 ? '\nChange ${money(sale.change!)}' : ''}'),
          if (Pos.lastStockMoves.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Text('Stock', style: TextStyle(fontWeight: FontWeight.w600)),
            for (final m in Pos.lastStockMoves)
              Text(
                m.ok
                    ? '${m.product} – ${m.store}: ${m.before} → ${m.actual ?? m.expected}'
                    : '⚠ ${m.product} – ${m.store}: should be ${m.expected}, database shows ${m.actual}',
                style: TextStyle(
                  fontSize: 13,
                  color: m.ok ? null : Theme.of(ctx).colorScheme.error,
                  fontWeight: m.ok ? null : FontWeight.w700,
                ),
              ),
          ],
        ]),
      ),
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
