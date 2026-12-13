import 'package:cloud_firestore/cloud_firestore.dart' show FirebaseFirestore, FieldValue, GetOptions, Source;

import 'data.dart';
import 'order_docs.dart';
import 'orders.dart';
import 'pos.dart';
import 'receipt.dart';
import 'widgets.dart' show friendlyError, isAppRefusal;

/// One line of the system check report.
class CheckResult {
  final String name;
  final bool ok;
  final String detail;
  const CheckResult(this.name, this.ok, this.detail);
}

/// End-to-end check on the REAL database with a temporary test company, storage units and
/// product: till sales with every payment type, discounts, delivery charge, price change,
/// reserved stock, overselling, refunds, money totals, orders (complete / change / replace /
/// cancel) and the documents. Every stock and money figure is checked against the database.
/// Everything it creates is deleted at the end (stock-audit lines stay, labelled
/// "System check item", because the audit can never be edited).
class SystemCheck {
  SystemCheck(this.onResult);
  final void Function(CheckResult r) onResult;
  final _fs = FirebaseFirestore.instance;
  final _results = <CheckResult>[];

  String? _companyId, _displayId, _storageId, _productA, _productB, _orderId, _batchOrderId;
  final _saleIds = <String>[];

  List<CheckResult> get results => _results;
  bool get allPassed => _results.isNotEmpty && _results.every((r) => r.ok);

  void _add(String name, bool ok, String detail) {
    final r = CheckResult(name, ok, detail);
    _results.add(r);
    onResult(r);
  }

  bool _eq(double a, double b) => (a - b).abs() < 0.005;

  Future<int> _qty(String id) async {
    final d = await _fs.collection('products').doc(id).get(const GetOptions(source: Source.server));
    return (d.data()?['quantity'] as num?)?.toInt() ?? -999;
  }

  Future<Product> _product(String id) async =>
      Product.fromDoc(await _fs.collection('products').doc(id).get(const GetOptions(source: Source.server)));

  Future<Sale> _sell(
    int qty, {
    required PayMethod method,
    double? price,
    double? received,
    double cardPart = 0,
    double discountPercent = 0,
    double? discountFixed,
    bool delivery = false,
    double deliveryCharge = 0,
    String customer = '',
  }) async {
    final p = await _product(_productA!);
    final line = CartLine(p, storeName: 'Display Unit', companyName: 'ZZ System check', qty: qty, unitPrice: 100);
    if (price != null) line.unitPrice = price;
    final sale = await Pos.completeSale(
      cart: [line],
      method: method,
      received: received,
      cardPart: cardPart,
      customerName: customer,
      customerPhone: customer.isEmpty ? '' : '55500000',
      discountPercent: discountPercent,
      discountFixed: discountFixed,
      delivery: delivery,
      deliveryAddress: delivery ? 'Test address' : '',
      deliveryCharge: deliveryCharge,
      test: true,
    );
    _saleIds.add(sale.id);
    return sale;
  }

  Future<Sale> _reload(Sale s) async =>
      Sale.fromDoc(await Pos.col.doc(s.id).get(const GetOptions(source: Source.server)));

  Future<void> _step(String name, Future<String> Function() body) async {
    try {
      final detail = await body();
      _add(name, true, detail);
    } catch (e) {
      _add(name, false, friendlyError(e));
    }
  }

  void _expect(bool ok, String what) {
    if (!ok) throw StateError(what);
  }

  Future<void> run() async {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    try {
      // ---------------- set up ----------------
      await _step('Set up test company, storage units and product', () async {
        final c = await _fs.collection('companies').add({
          'name': 'ZZ System check',
          'description': 'Temporary – created by System check, deleted automatically',
          'createdAt': FieldValue.serverTimestamp(),
          'updatedAt': FieldValue.serverTimestamp(),
        });
        _companyId = c.id;
        Future<String> store(String name) async => (await _fs.collection('stores').add({
              'companyId': c.id,
              'name': name,
              'address': '',
              'createdAt': FieldValue.serverTimestamp(),
              'updatedAt': FieldValue.serverTimestamp(),
            }))
                .id;
        _displayId = await store('Display Unit');
        _storageId = await store('Storage Unit A');
        const prices = Prices(cost: 40, wholesale: 70, retail: 100);
        _productA = await Db.createProduct(
          companyId: c.id, storeId: _displayId!, name: 'System check item', sku: 'SYSCHECK$stamp',
          prices: prices, quantity: 10, reorderLevel: null, description: '');
        _productB = await Db.createProduct(
          companyId: c.id, storeId: _storageId!, name: 'System check item', sku: 'SYSCHECK$stamp',
          prices: prices, quantity: 5, reorderLevel: null, description: '');
        _expect(await _qty(_productA!) == 10 && await _qty(_productB!) == 5, 'Test stock was not saved');
        return 'Display Unit 10, Storage Unit A 5 (retail QAR 100)';
      });
      if (_productA == null) return;

      // ---------------- till sales ----------------
      late Sale cashSale, discountSale, reservedSale;
      await _step('Cash sale: 2 × 100, customer pays 250', () async {
        cashSale = await _sell(2, method: PayMethod.cash, received: 250);
        final q = await _qty(_productA!);
        _expect(q == 8, 'Stock should be 8, database shows $q');
        _expect(_eq(cashSale.total, 200) && _eq(cashSale.change ?? -1, 50) && _eq(cashSale.cashAmount, 200),
            'Total ${cashSale.total}, change ${cashSale.change}, cash ${cashSale.cashAmount}');
        return 'Stock 10 → 8 · total 200 · change 50';
      });
      await _step('Card + cash split: card 30, cash 70', () async {
        final s = await _sell(1, method: PayMethod.split, cardPart: 30, received: 70);
        final q = await _qty(_productA!);
        _expect(q == 7, 'Stock should be 7, database shows $q');
        _expect(_eq(s.cardAmount, 30) && _eq(s.cashAmount, 70) && _eq(s.total, 100), 'card ${s.cardAmount} cash ${s.cashAmount}');
        return 'Stock 8 → 7 · card 30 + cash 70';
      });
      await _step('10% discount, paid by card', () async {
        discountSale = await _sell(1, method: PayMethod.card, discountPercent: 10);
        final q = await _qty(_productA!);
        _expect(q == 6, 'Stock should be 6, database shows $q');
        _expect(_eq(discountSale.total, 90) && _eq(discountSale.discountAmount, 10), 'total ${discountSale.total}');
        return 'Stock 7 → 6 · total 90 (10 off)';
      });
      await _step('Delivery with QAR 15 charge, cash', () async {
        final s = await _sell(1, method: PayMethod.cash, delivery: true, deliveryCharge: 15, customer: 'Test customer');
        final q = await _qty(_productA!);
        _expect(q == 5, 'Stock should be 5, database shows $q');
        _expect(_eq(s.total, 115) && s.delivery && _eq(s.deliveryCharge, 15), 'total ${s.total}');
        return 'Stock 6 → 5 · total 115';
      });
      await _step('Goodwill discount QAR 20, cash', () async {
        final s = await _sell(1, method: PayMethod.cash, discountFixed: 20);
        final q = await _qty(_productA!);
        _expect(q == 4, 'Stock should be 4, database shows $q');
        _expect(_eq(s.total, 80) && s.discountIsAmount, 'total ${s.total}');
        return 'Stock 5 → 4 · total 80';
      });
      await _step('Credit sale needs a customer; then on credit', () async {
        var refused = false;
        try {
          await _sell(1, method: PayMethod.credit);
        } catch (e) {
          refused = isAppRefusal(e); // the app's own "not enough stock" etc. (wrapped in a browser)
        }
        _expect(refused, 'A credit sale without a customer was allowed');
        final s = await _sell(1, method: PayMethod.credit, customer: 'Test customer');
        final q = await _qty(_productA!);
        _expect(q == 3, 'Stock should be 3, database shows $q');
        _expect(_eq(s.creditDue, 100), 'owed ${s.creditDue}');
        return 'Refused without customer · stock 4 → 3 · 100 owed';
      });
      await _step('Reserved: stock held, no money taken', () async {
        reservedSale = await _sell(1, method: PayMethod.reserved, customer: 'Test customer');
        final q = await _qty(_productA!);
        _expect(q == 2, 'Stock should be 2, database shows $q');
        _expect(reservedSale.isReserved && _eq(reservedSale.takings, 0) && _eq(reservedSale.cashAmount + reservedSale.cardAmount, 0),
            'reserved sale took money');
        return 'Stock 3 → 2 · takings 0 · 100 of stock held';
      });
      await _step('Price changed at the till: 100 → 60', () async {
        final s = await _sell(1, method: PayMethod.cash, price: 60);
        final q = await _qty(_productA!);
        _expect(q == 1, 'Stock should be 1, database shows $q');
        _expect(_eq(s.total, 60) && _eq(s.lines.first.originalPrice ?? 0, 100), 'total ${s.total}');
        return 'Stock 2 → 1 · total 60 (normally 100)';
      });
      await _step('Selling more than in stock is refused', () async {
        var refused = false;
        try {
          await _sell(2, method: PayMethod.cash);
        } catch (e) {
          refused = isAppRefusal(e); // the app's own "not enough stock" etc. (wrapped in a browser)
        }
        final q = await _qty(_productA!);
        _expect(refused, 'Selling 2 with 1 in stock was allowed');
        _expect(q == 1, 'Stock changed to $q');
        return 'Refused · stock stays 1';
      });

      // ---------------- refunds ----------------
      await _step('Refund 1 of the cash sale', () async {
        await Pos.refund(await _reload(cashSale), qtyByLine: {0: 1}, method: PayMethod.cash);
        final s = await _reload(cashSale);
        final q = await _qty(_productA!);
        _expect(q == 2, 'Stock should be 2, database shows $q');
        _expect(_eq(s.refundedTotal, 100) && s.partlyRefunded, 'refunded ${s.refundedTotal}');
        return 'Stock 1 → 2 · 100 refunded';
      });
      await _step('Refunding more than was sold is refused', () async {
        var refused = false;
        try {
          await Pos.refund(await _reload(cashSale), qtyByLine: {0: 2}, method: PayMethod.cash);
        } catch (e) {
          refused = isAppRefusal(e); // the app's own "not enough stock" etc. (wrapped in a browser)
        }
        final q = await _qty(_productA!);
        _expect(refused && q == 2, 'Over-refund allowed or stock changed ($q)');
        return 'Refused · stock stays 2';
      });
      await _step('Refund of the discounted sale gives back what was paid', () async {
        await Pos.refund(await _reload(discountSale), qtyByLine: {0: 1}, method: PayMethod.card);
        final s = await _reload(discountSale);
        final q = await _qty(_productA!);
        _expect(q == 3, 'Stock should be 3, database shows $q');
        _expect(_eq(s.refundedTotal, 90) && s.fullyRefunded, 'refunded ${s.refundedTotal}');
        return 'Stock 2 → 3 · 90 refunded (not 100)';
      });
      await _step('Return reserved stock', () async {
        await Pos.refund(await _reload(reservedSale), qtyByLine: {0: 1}, method: PayMethod.reserved);
        final q = await _qty(_productA!);
        _expect(q == 4, 'Stock should be 4, database shows $q');
        return 'Stock 3 → 4 · no money paid out';
      });

      // ---------------- money ----------------
      await _step('Money totals (as in the reports)', () async {
        final sales = [for (final id in _saleIds) Sale.fromDoc(await Pos.col.doc(id).get(const GetOptions(source: Source.server)))];
        final takings = sales.fold<double>(0, (a, s) => a + s.takings);
        final cash = sales.where((s) => !s.isReserved).fold<double>(0, (a, s) => a + s.cashAmount);
        final card = sales.where((s) => !s.isReserved).fold<double>(0, (a, s) => a + s.cardAmount);
        // Sales 200+100+90+115+80+100(credit)+60 = 745, minus refunds 100+90 = 555.
        _expect(_eq(takings, 555), 'Net takings should be 555, got $takings');
        _expect(_eq(cash, 200 + 70 + 115 + 80 + 60), 'Cash should be 525, got $cash');
        _expect(_eq(card, 30 + 90), 'Card should be 120, got $card');
        return 'Net 555 · cash 525 · card 120 · credit 100 · reserved not counted';
      });

      // ---------------- orders ----------------
      final number = 'PO-CHK-${stamp % 100000}';
      OrderLine line(String productId, String storeId, String storeName, int qty) => OrderLine(
            productId: productId,
            productName: 'System check item',
            sku: 'SYSCHECK$stamp',
            storeId: storeId,
            storeName: storeName,
            companyId: _companyId!,
            quantity: qty,
            unitPrice: 70,
            retailPrice: 100,
            wholesalePrice: 70,
          );
      PurchaseOrder order(List<OrderLine> lines, OrderStatus status) => PurchaseOrder(
          id: _orderId!, number: number, customerName: 'Test customer', lines: lines, status: status);
      _orderId = Orders.newId();
      await _step('Order: complete 2 from Storage Unit A', () async {
        await Orders.complete(order([line(_productB!, _storageId!, 'Storage Unit A', 2)], OrderStatus.draft));
        final q = await _qty(_productB!);
        _expect(q == 3, 'Storage Unit A should be 3, database shows $q');
        return 'Storage Unit A 5 → 3';
      });
      await _step('Order: change quantity 2 → 4 after completing', () async {
        await Orders.saveCompleted(order([line(_productB!, _storageId!, 'Storage Unit A', 4)], OrderStatus.completed));
        final q = await _qty(_productB!);
        _expect(q == 1, 'Storage Unit A should be 1, database shows $q');
        return 'Storage Unit A 3 → 1';
      });
      await _step('Order: replace product (Storage Unit A → Display Unit)', () async {
        await Orders.saveCompleted(order([line(_productA!, _displayId!, 'Display Unit', 1)], OrderStatus.completed));
        final qb = await _qty(_productB!);
        final qa = await _qty(_productA!);
        _expect(qb == 5 && qa == 3, 'Expected A 3 / B 5, database shows A $qa / B $qb');
        return 'Storage Unit A back to 5 · Display Unit 4 → 3';
      });
      await _step('Order: taking more than in stock is refused', () async {
        var refused = false;
        try {
          await Orders.saveCompleted(order([line(_productA!, _displayId!, 'Display Unit', 50)], OrderStatus.completed));
        } catch (e) {
          refused = isAppRefusal(e); // the app's own "not enough stock" etc. (wrapped in a browser)
        }
        final qa = await _qty(_productA!);
        _expect(refused && qa == 3, 'Allowed, or stock changed ($qa)');
        return 'Refused · Display Unit stays 3';
      });
      await _step('Documents: delivery note, invoice, purchase order, receipt', () async {
        final o = order([line(_productA!, _displayId!, 'Display Unit', 1)], OrderStatus.completed);
        for (final t in OrderDocType.values) {
          final pdf = await buildOrderDocPdf(o, t);
          _expect(pdf.length > 1000, '${orderDocTitle(t)} could not be made');
        }
        final r = await buildReceiptPdf(await _reload(cashSale));
        _expect(r.length > 500, 'Receipt could not be made');
        return 'All 4 documents made';
      });
      await _step('Order: cancel returns the stock', () async {
        await Orders.cancel(order([line(_productA!, _displayId!, 'Display Unit', 1)], OrderStatus.completed));
        final qa = await _qty(_productA!);
        _expect(qa == 4, 'Display Unit should be 4, database shows $qa');
        return 'Display Unit 3 → 4';
      });

      // ---------------- batches ----------------
      String? batchProduct;
      final now = DateTime.now();
      final soon = DateTime(now.year, now.month + 2, 1), later = DateTime(now.year + 1, now.month, 1);
      String show(List<Batch> b) => b.map((x) => '${x.code} ${x.qty}').join(', ');
      await _step('Batches: product with 2 batches (CHKA 3 expires first, CHKB 10)', () async {
        batchProduct = await Db.createProduct(
          companyId: _companyId!, storeId: _displayId!, name: 'System check batch item', sku: 'SYSCHKB$stamp',
          prices: const Prices(cost: 40, wholesale: 70, retail: 100), quantity: 13, reorderLevel: null,
          description: '', batches: [Batch('CHKB', later, 10), Batch('CHKA', soon, 3)]);
        final p = await _product(batchProduct!);
        _expect(p.quantity == 13 && p.batches.length == 2 && p.batchCode == 'CHKA',
            'Expected 13 in CHKA 3 / CHKB 10 (CHKA first), got ${p.quantity}: ${show(p.batches)}');
        return 'Stock 13 · sold first: CHKA';
      });
      late Sale batchSale;
      await _step('Batches: till sells 4 → 3 from CHKA, 1 from CHKB', () async {
        final p = await _product(batchProduct!);
        final cart = CartLine(p, storeName: 'Display Unit', companyName: 'ZZ System check', qty: 4, unitPrice: 100);
        batchSale = await Pos.completeSale(cart: [cart], method: PayMethod.cash, received: 400, test: true);
        _saleIds.add(batchSale.id);
        final after = await _product(batchProduct!);
        final line = (await _reload(batchSale)).lines.first;
        _expect(after.quantity == 9 && after.batches.length == 1 && after.batches.first.code == 'CHKB' && after.batches.first.qty == 9,
            'Expected CHKB 9 left, got ${after.quantity}: ${show(after.batches)}');
        _expect(line.batches.length == 2, 'The sale should record 2 batches, has ${line.batches.length}');
        return 'Left: CHKB 9 · receipt shows CHKA ×3, CHKB ×1';
      });
      await _step('Batches: refund 1 goes back to its batch', () async {
        await Pos.refund(await _reload(batchSale), qtyByLine: {0: 1}, method: PayMethod.cash);
        final after = await _product(batchProduct!);
        _expect(after.quantity == 10 && Batches.total(after.batches) == 10,
            'Expected 10 in batches, got ${after.quantity}: ${show(after.batches)}');
        return 'Stock 10 · ${show(after.batches)}';
      });
      await _step('Batches: till sale with the customer\'s batch chosen (CHKB)', () async {
        // Add CHKA back first: 2 units of a batch that expires first.
        final p0 = await _product(batchProduct!);
        await Db.updateProduct(batchProduct!,
            companyId: _companyId!, storeId: _displayId!, name: p0.name, sku: p0.sku,
            prices: const Prices(cost: 40, wholesale: 70, retail: 100),
            quantity: p0.quantity + 2, previousQuantity: p0.quantity, reorderLevel: null, description: '',
            batches: [...p0.batches, Batch('CHKA', soon, 2)]);
        final p = await _product(batchProduct!);
        final cart = CartLine(p, storeName: 'Display Unit', companyName: 'ZZ System check', qty: 1, unitPrice: 100)
          ..batch = 'CHKB';
        final s = await Pos.completeSale(cart: [cart], method: PayMethod.card, test: true);
        _saleIds.add(s.id);
        final after = await _product(batchProduct!);
        final inA = after.batches.where((x) => x.code == 'CHKA').fold<int>(0, (n, x) => n + x.qty);
        final inB = after.batches.where((x) => x.code == 'CHKB').fold<int>(0, (n, x) => n + x.qty);
        _expect(after.quantity == 11 && inA == 2 && inB == 9, 'Expected CHKA 2 / CHKB 9, got ${show(after.batches)}');
        return 'CHKA stays 2 · CHKB 10 → 9';
      });
      await _step('Batches: order takes the chosen batch, cancel puts it back', () async {
        final l = OrderLine(
          productId: batchProduct!, productName: 'System check batch item', sku: 'SYSCHKB$stamp',
          storeId: _displayId!, storeName: 'Display Unit', companyId: _companyId!,
          quantity: 3, unitPrice: 70, batchPref: 'CHKB');
        _batchOrderId = Orders.newId();
        await Orders.complete(PurchaseOrder(
            id: _batchOrderId!, number: '$number-B', customerName: 'Test customer', lines: [l], status: OrderStatus.draft));
        var after = await _product(batchProduct!);
        final inB = after.batches.where((x) => x.code == 'CHKB').fold<int>(0, (n, y) => n + y.qty);
        _expect(after.quantity == 8 && inB == 6, 'Expected CHKB 6 after the order, got ${show(after.batches)}');
        final saved = PurchaseOrder.fromDoc(await _fs.collection('purchaseOrders').doc(_batchOrderId).get(const GetOptions(source: Source.server)));
        final pdf = await buildOrderDocPdf(saved, OrderDocType.deliveryNote);
        _expect(pdf.length > 1000, 'Delivery note could not be made');
        await Orders.cancel(saved);
        after = await _product(batchProduct!);
        final inB2 = after.batches.where((x) => x.code == 'CHKB').fold<int>(0, (n, y) => n + y.qty);
        _expect(after.quantity == 11 && inB2 == 9, 'Expected CHKB 9 after cancelling, got ${show(after.batches)}');
        return 'CHKB 9 → 6 → 9 · delivery note made';
      });
    } finally {
      await _cleanUp();
    }
  }

  Future<void> _cleanUp() async {
    final problems = <String>[];
    for (final id in _saleIds) {
      try {
        await Pos.col.doc(id).delete();
      } catch (e) {
        problems.add('sale');
      }
    }
    for (final id in [_orderId, _batchOrderId]) {
      if (id == null) continue;
      try {
        await _fs.collection('purchaseOrders').doc(id).delete();
      } catch (_) {
        // the order may never have been created
      }
    }
    if (_companyId != null) {
      try {
        await Db.deleteCompany(_companyId!);
      } catch (e) {
        problems.add('test company');
      }
    }
    _add('Clean up test data', problems.isEmpty,
        problems.isEmpty ? 'Test sales, order, products, storage units and company deleted' : 'Could not delete: ${problems.toSet().join(', ')} (publish the latest rules)');
  }
}
