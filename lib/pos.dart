import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;

import 'audit.dart';
import 'auth.dart';
import 'customers.dart';
import 'data.dart';

// =====================================================================
//  Point of sale (the app's own till)
//
//  sales/{id}
//    number            e.g. S261204-095212-K7
//    createdAt, createdBy, createdByName
//    lines: [{productId, name, sku, storeId, storeName, companyId, companyName,
//             qty, unitPrice, refundedQty}]
//    total, units
//    customerName, customerPhone   (optional; needed for credit and delivery)
//    fulfilment        store | delivery;  deliveryAddress (delivery only)
//    subtotal, discountPercent, discountAmount, deliveryCharge
//                      total = subtotal − discount + delivery charge
//    method            cash | card | credit | split    (card is taken on the card machine by hand;
//                      credit = customer pays later; split = part card, part cash)
//    cardAmount, cashAmount         how the total was paid (split shows both)
//    received, change  (cash part only)
//    note
//    refundedTotal, status (completed | partly_refunded | refunded)
//    refunds: [{at, byId, byName, method, reason, total, lines: [{index, qty, amount}]}]
//
//  A sale takes the stock off the product (its Display Store) in the same transaction,
//  and refuses to sell more than is in stock. Every change goes in the stock audit.
//  Staff can sell; only admins can refund.
// =====================================================================

enum PayMethod { cash, card, credit, split, reserved, other }

/// The ways the till offers (other is only kept for older sales).
const tillPayMethods = [PayMethod.cash, PayMethod.card, PayMethod.credit, PayMethod.split, PayMethod.reserved];

PayMethod payMethodFrom(String? s) => PayMethod.values.firstWhere((m) => m.name == s, orElse: () => PayMethod.cash);

String payMethodLabel(PayMethod m) => switch (m) {
      PayMethod.cash => 'Cash',
      PayMethod.card => 'Card',
      PayMethod.credit => 'Credit',
      PayMethod.split => 'Card + cash',
      PayMethod.reserved => 'Reserved',
      PayMethod.other => 'Other',
    };

/// A product in the till's basket.
class CartLine {
  final Product product;
  final String storeName;
  final String companyName;
  int qty;
  double unitPrice;
  final double originalPrice; // the product's price when added (to show a price change)

  /// Batch the customer has (code); null = the one that expires first.
  String? batch;
  CartLine(this.product, {required this.storeName, required this.companyName, this.qty = 1, required this.unitPrice})
      : originalPrice = unitPrice;
  double get total => unitPrice * qty;
  bool get priceChanged => (unitPrice - originalPrice).abs() > 0.004;
}

class SaleLine {
  final String productId;
  final String name;
  final String sku;
  final String storeId;
  final String storeName;
  final String companyId;
  final String companyName;
  final int qty;
  final double unitPrice;
  final int refundedQty;

  /// The normal price when it was changed at the till (null = not changed).
  final double? originalPrice;

  /// Which batches the units came from (empty for products without batches).
  final List<BatchTake> batches;

  const SaleLine({
    required this.productId,
    required this.name,
    required this.sku,
    required this.storeId,
    required this.storeName,
    required this.companyId,
    required this.companyName,
    required this.qty,
    required this.unitPrice,
    this.refundedQty = 0,
    this.originalPrice,
    this.batches = const [],
  });

  double get total => unitPrice * qty;
  int get refundable => qty - refundedQty;

  Map<String, dynamic> toMap() => {
        'productId': productId,
        'name': name,
        'sku': sku,
        'storeId': storeId,
        'storeName': storeName,
        'companyId': companyId,
        'companyName': companyName,
        'qty': qty,
        'unitPrice': unitPrice,
        'refundedQty': refundedQty,
        if (originalPrice != null) 'originalPrice': originalPrice,
        if (batches.isNotEmpty) 'batches': [for (final b in batches) b.toMap()],
      };

  factory SaleLine.fromMap(Map<String, dynamic> d) => SaleLine(
        productId: (d['productId'] as String?) ?? '',
        name: (d['name'] as String?) ?? '',
        sku: (d['sku'] as String?) ?? '',
        storeId: (d['storeId'] as String?) ?? '',
        storeName: (d['storeName'] as String?) ?? '',
        companyId: (d['companyId'] as String?) ?? '',
        companyName: (d['companyName'] as String?) ?? '',
        qty: (d['qty'] as num?)?.toInt() ?? 0,
        unitPrice: (d['unitPrice'] as num?)?.toDouble() ?? 0,
        refundedQty: (d['refundedQty'] as num?)?.toInt() ?? 0,
        originalPrice: (d['originalPrice'] as num?)?.toDouble(),
        batches: BatchTake.listFrom(d['batches']),
      );

  SaleLine withRefunded(int refunded) => SaleLine(
        productId: productId,
        name: name,
        sku: sku,
        storeId: storeId,
        storeName: storeName,
        companyId: companyId,
        companyName: companyName,
        qty: qty,
        unitPrice: unitPrice,
        refundedQty: refunded,
        originalPrice: originalPrice,
        batches: batches,
      );
}

class SaleRefund {
  final DateTime? at;
  final String byName;
  final PayMethod method;
  final String reason;
  final double total;
  final int units;
  const SaleRefund({this.at, required this.byName, required this.method, required this.reason, required this.total, required this.units});

  factory SaleRefund.fromMap(Map<String, dynamic> d) => SaleRefund(
        at: d['at'] is Timestamp ? (d['at'] as Timestamp).toDate() : null,
        byName: (d['byName'] as String?) ?? '',
        method: payMethodFrom(d['method'] as String?),
        reason: (d['reason'] as String?) ?? '',
        total: (d['total'] as num?)?.toDouble() ?? 0,
        units: [for (final l in (d['lines'] as List? ?? const [])) if (l is Map) (l['qty'] as num?)?.toInt() ?? 0]
            .fold(0, (a, b) => a + b),
      );
}

class Sale {
  final String id;
  final String number;
  final DateTime? createdAt;
  final String createdByName;
  final List<SaleLine> lines;
  final double total;
  final PayMethod method;
  final double? received;
  final double? change;
  final String note;
  final double refundedTotal;
  final List<SaleRefund> refunds;
  final String customerName;
  final String customerPhone;
  final double cardAmount;
  final double cashAmount;
  final String customerId; // customers/{id} (phone digits), '' if no phone was given
  final bool newCustomer; // first sale for this phone number
  final double subtotal;
  final double discountPercent;
  final double discountAmount;
  final bool delivery;
  final String deliveryAddress;
  final double deliveryCharge;
  final bool discountIsAmount; // goodwill amount (QAR) rather than a percentage

  String get discountLabel => discountIsAmount
      ? 'goodwill ${discountAmount.toStringAsFixed(2)}'
      : '${discountPercent.toStringAsFixed(discountPercent % 1 == 0 ? 0 : 1)}%';

  /// What one unit of a line actually cost the customer (after the sale's discount).
  double paidUnitPrice(SaleLine l) => l.unitPrice * (1 - discountPercent / 100);

  /// Reserved: stock is held for the customer and leaves the Display Unit, but no money
  /// is taken (not counted in takings). Returning it (refund) puts the stock back.
  bool get isReserved => method == PayMethod.reserved;

  /// Money this sale brings in (0 for reserved stock), after refunds.
  double get takings => isReserved ? 0 : net;

  /// Amount the customer still owes (credit sales), after refunds.
  double get creditDue => method == PayMethod.credit ? net : 0;

  const Sale({
    required this.id,
    required this.number,
    required this.createdAt,
    required this.createdByName,
    required this.lines,
    required this.total,
    required this.method,
    required this.received,
    required this.change,
    required this.note,
    required this.refundedTotal,
    required this.refunds,
    this.customerName = '',
    this.customerPhone = '',
    this.cardAmount = 0,
    this.cashAmount = 0,
    this.customerId = '',
    this.newCustomer = false,
    double? subtotal,
    this.discountPercent = 0,
    this.discountAmount = 0,
    this.delivery = false,
    this.deliveryAddress = '',
    this.deliveryCharge = 0,
    this.discountIsAmount = false,
  }) : subtotal = subtotal ?? total;

  int get units => lines.fold(0, (a, l) => a + l.qty);
  double get net => total - refundedTotal;
  bool get fullyRefunded => lines.every((l) => l.refundable <= 0);
  bool get partlyRefunded => refundedTotal > 0 && !fullyRefunded;

  String get statusLabel => fullyRefunded ? 'Refunded' : (partlyRefunded ? 'Partly refunded' : 'Completed');

  factory Sale.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) =>
      Sale.fromMap(doc.id, doc.data() ?? const <String, dynamic>{});

  /// From the saved fields (also used right after a sale, without reading it back).
  factory Sale.fromMap(String id, Map<String, dynamic> d, {DateTime? createdAt}) {
    final ts = d['createdAt'];
    return Sale(
      id: id,
      number: (d['number'] as String?) ?? id,
      createdAt: ts is Timestamp ? ts.toDate() : createdAt,
      createdByName: (d['createdByName'] as String?) ?? '',
      lines: [
        for (final l in (d['lines'] as List? ?? const []))
          if (l is Map) SaleLine.fromMap(l.cast<String, dynamic>()),
      ],
      total: (d['total'] as num?)?.toDouble() ?? 0,
      method: payMethodFrom(d['method'] as String?),
      received: (d['received'] as num?)?.toDouble(),
      change: (d['change'] as num?)?.toDouble(),
      note: (d['note'] as String?) ?? '',
      refundedTotal: (d['refundedTotal'] as num?)?.toDouble() ?? 0,
      refunds: [
        for (final r in (d['refunds'] as List? ?? const []))
          if (r is Map) SaleRefund.fromMap(r.cast<String, dynamic>()),
      ],
      customerName: (d['customerName'] as String?) ?? '',
      customerPhone: (d['customerPhone'] as String?) ?? '',
      customerId: (d['customerId'] as String?) ?? '',
      newCustomer: d['newCustomer'] == true,
      subtotal: (d['subtotal'] as num?)?.toDouble(),
      discountPercent: (d['discountPercent'] as num?)?.toDouble() ?? 0,
      discountAmount: (d['discountAmount'] as num?)?.toDouble() ?? 0,
      delivery: d['fulfilment'] == 'delivery',
      deliveryAddress: (d['deliveryAddress'] as String?) ?? '',
      deliveryCharge: (d['deliveryCharge'] as num?)?.toDouble() ?? 0,
      discountIsAmount: d['discountType'] == 'amount',
      cardAmount: (d['cardAmount'] as num?)?.toDouble() ??
          (payMethodFrom(d['method'] as String?) == PayMethod.card ? (d['total'] as num?)?.toDouble() ?? 0 : 0),
      cashAmount: (d['cashAmount'] as num?)?.toDouble() ??
          (payMethodFrom(d['method'] as String?) == PayMethod.cash ? (d['total'] as num?)?.toDouble() ?? 0 : 0),
    );
  }
}

/// Display Stores are the shop floor: the till sells from them (any store whose name contains "display").
bool isDisplayStore(String name) => name.toLowerCase().contains('display');

/// One product's stock change from a sale, checked against the server afterwards.
class StockMove {
  final String product;
  final String store;
  final int before;
  final int expected;
  final int? actual; // read back from the server after the sale (null = couldn't check)
  const StockMove(this.product, this.store, this.before, this.expected, this.actual);
  bool get ok => actual == null || actual == expected;
}

class Pos {
  Pos._();

  /// Stock changes of the last sale on this device, filled in a moment after the sale
  /// (checked on the server in the background, so the till is ready again straight away).
  static final ValueNotifier<List<StockMove>> stockCheck = ValueNotifier(const []);

  static FirebaseFirestore get _fs => FirebaseFirestore.instance;
  static CollectionReference<Map<String, dynamic>> get col => _fs.collection('sales');
  static CollectionReference<Map<String, dynamic>> get _products => _fs.collection('products');

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String newNumber() {
    final n = DateTime.now();
    const letters = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final r = Random();
    final tag = String.fromCharCodes([for (var i = 0; i < 2; i++) letters.codeUnitAt(r.nextInt(letters.length))]);
    return 'S${_two(n.year % 100)}${_two(n.month)}${_two(n.day)}-${_two(n.hour)}${_two(n.minute)}${_two(n.second)}-$tag';
  }

  static String _meName() {
    final me = currentUser.value;
    if (me == null) return '';
    return me.displayName.isEmpty ? me.username : me.displayName;
  }

  /// Sells [cart]: checks the live stock of every product, takes it off and saves the sale,
  /// all at once. Throws a readable error if something is no longer in stock.
  static Future<Sale> completeSale({
    required List<CartLine> cart,
    required PayMethod method,
    double? received,
    double cardPart = 0,
    String customerName = '',
    String customerPhone = '',
    double discountPercent = 0,
    double? discountFixed, // a fixed goodwill amount (QAR) instead of a percentage
    bool delivery = false,
    String deliveryAddress = '',
    double deliveryCharge = 0,
    String note = '',
    bool test = false, // made by the System check (deleted afterwards)
  }) async {
    if (deliveryCharge < 0) throw StateError('The delivery charge can\'t be negative.');
    final charge = delivery ? double.parse(deliveryCharge.toStringAsFixed(2)) : 0.0;
    if (cart.isEmpty) throw StateError('The basket is empty.');
    if (discountPercent < 0 || discountPercent > 100) throw StateError('Discount must be between 0% and 100%.');
    if (delivery &&
        (customerName.trim().isEmpty || customerPhone.trim().isEmpty || deliveryAddress.trim().isEmpty)) {
      throw StateError('For a delivery, enter the customer or company name, phone number and address.');
    }
    if ((method == PayMethod.credit || method == PayMethod.reserved) &&
        (customerName.trim().isEmpty || customerPhone.trim().isEmpty)) {
      throw StateError('For ${method == PayMethod.reserved ? 'reserved stock' : 'a credit sale'}, '
          'enter the customer or company name and phone number.');
    }
    final me = currentUser.value;
    if (me == null) throw StateError('Please sign in again.');
    final saleRef = col.doc();
    final number = newNumber();
    final subtotal = cart.fold<double>(0, (a, l) => a + l.total);
    if (discountFixed != null) {
      if (discountFixed < 0 || discountFixed > subtotal) {
        throw StateError('The discount can\'t be more than the total.');
      }
      // Kept as a percentage too, so refunds give back what was actually paid.
      discountPercent = subtotal <= 0 ? 0 : discountFixed / subtotal * 100;
    }
    final discountAmount = discountFixed != null
        ? double.parse(discountFixed.toStringAsFixed(2))
        : double.parse((subtotal * discountPercent / 100).toStringAsFixed(2));
    final total = subtotal - discountAmount + charge;
    // How the total is paid.
    final double cardAmount, cashAmount;
    switch (method) {
      case PayMethod.card:
        cardAmount = total;
        cashAmount = 0;
      case PayMethod.split:
        if (cardPart <= 0 || cardPart >= total) {
          throw StateError('For card + cash, the card part must be more than 0 and less than the total.');
        }
        cardAmount = cardPart;
        cashAmount = total - cardPart;
      case PayMethod.cash:
        cardAmount = 0;
        cashAmount = total;
      case PayMethod.credit:
      case PayMethod.reserved:
      case PayMethod.other:
        cardAmount = 0;
        cashAmount = 0;
    }
    final takesCash = cashAmount > 0;
    final change = takesCash && received != null ? received - cashAmount : null;
    if (change != null && change < -0.001) throw StateError('Cash received is less than the cash to pay.');

    var beforeQty = <int>[];
    var saved = <String, dynamic>{};
    final custKey = phoneKey(customerPhone);
    final custRef = custKey.isEmpty ? null : Customers.col.doc(custKey);
    await _fs.runTransaction((tx) async {
      // 1. Read the live stock of every product, and the customer (reads must come first).
      final custSnap = custRef == null ? null : await tx.get(custRef);
      final isNewCustomer = custSnap != null && !custSnap.exists;
      final snaps = <DocumentSnapshot<Map<String, dynamic>>>[];
      for (final l in cart) {
        snaps.add(await tx.get(_products.doc(l.product.id)));
      }
      final before = <int>[];
      for (var i = 0; i < cart.length; i++) {
        final l = cart[i];
        final snap = snaps[i];
        if (!snap.exists) throw StateError('"${l.product.name}" no longer exists.');
        final qty = (snap.data()?['quantity'] as num?)?.toInt() ?? 0;
        if (qty < l.qty) {
          throw StateError(qty <= 0
              ? '"${l.product.name}" is out of stock.'
              : 'Only $qty of "${l.product.name}" left in stock.');
        }
        before.add(qty);
      }
      beforeQty = before;
      // Batches: the one the customer has first (if chosen), then the one that expires first.
      final batchLeft = <List<Batch>>[];
      final batchTaken = <List<BatchTake>>[];
      for (var i = 0; i < cart.length; i++) {
        final (left, taken) = Batches.take(
            Batches.fromProductData(snaps[i].data() ?? const <String, dynamic>{}), cart[i].qty,
            prefer: cart[i].batch);
        batchLeft.add(left);
        batchTaken.add(taken);
      }

      // 2. Save the sale, take the stock off and record it in the audit.
      saved = {
        'number': number,
        'createdAt': FieldValue.serverTimestamp(),
        'createdBy': me.uid,
        'createdByName': _meName(),
        'lines': [
          for (final (i, l) in cart.indexed)
            SaleLine(
              productId: l.product.id,
              name: l.product.name,
              sku: l.product.sku,
              storeId: l.product.storeId,
              storeName: l.storeName,
              companyId: l.product.companyId,
              companyName: l.companyName,
              qty: l.qty,
              unitPrice: l.unitPrice,
              originalPrice: l.priceChanged ? l.originalPrice : null,
              batches: batchTaken[i],
            ).toMap(),
        ],
        'subtotal': subtotal,
        'discountPercent': discountPercent,
        'discountAmount': discountAmount,
        'discountType': discountFixed != null ? 'amount' : 'percent',
        'total': total,
        'units': cart.fold<int>(0, (a, l) => a + l.qty),
        'fulfilment': delivery ? 'delivery' : 'store',
        if (test) 'test': true,
        if (delivery) 'deliveryAddress': deliveryAddress.trim(),
        if (delivery) 'deliveryCharge': charge,
        'method': method.name,
        'cardAmount': cardAmount,
        'cashAmount': cashAmount,
        if (method == PayMethod.credit) 'creditDue': total,
        if (method == PayMethod.reserved) 'reservedValue': total,
        'customerName': customerName.trim(),
        'customerPhone': customerPhone.trim(),
        if (custRef != null) 'customerId': custKey,
        if (custRef != null) 'newCustomer': isNewCustomer,
        if (received != null && takesCash) 'received': received,
        if (change != null) 'change': change,
        'note': note,
        'refundedTotal': 0,
        'status': 'completed',
        'refunds': const <Map<String, dynamic>>[],
      };
      tx.set(saleRef, saved);
      // Save / update the customer (phone number = who they are).
      if (custRef != null) {
        final name = customerName.trim();
        tx.set(
          custRef,
          {
            'phoneKey': custKey,
            'phone': customerPhone.trim(),
            if (name.isNotEmpty) 'name': name,
            if (isNewCustomer) 'firstVisitAt': FieldValue.serverTimestamp(),
            'lastVisitAt': FieldValue.serverTimestamp(),
            'visits': FieldValue.increment(1),
            'totalSpent': FieldValue.increment(method == PayMethod.reserved ? 0 : total),
            'updatedAt': FieldValue.serverTimestamp(),
          },
          SetOptions(merge: true),
        );
      }
      for (var i = 0; i < cart.length; i++) {
        final l = cart[i];
        final after = before[i] - l.qty;
        tx.update(_products.doc(l.product.id), {
          'quantity': after,
          ...Batches.fields(batchLeft[i], after),
          'updatedAt': FieldValue.serverTimestamp(),
          'lastSaleId': saleRef.id,
        });
        tx.set(
          Audit.col.doc(),
          Audit.entry(
            type: AuditType.sale,
            productId: l.product.id,
            productName: l.product.name,
            sku: l.product.sku,
            storeId: l.product.storeId,
            companyId: l.product.companyId,
            place: PlaceNames(l.storeName, l.companyName),
            before: before[i],
            after: after,
            note: 'Till sale $number${batchTaken[i].isEmpty ? '' : ' – batch ${batchTaken[i].map((t) => '${t.code.isEmpty ? t.label : t.code} ×${t.qty}').join(', ')}'}',
          ),
        );
      }
    });

    // 3. In the background: double-check on the server that the stock really went down.
    final pending = [
      for (var i = 0; i < cart.length; i++)
        StockMove(cart[i].product.name, cart[i].storeName, i < beforeQty.length ? beforeQty[i] : cart[i].product.quantity,
            (i < beforeQty.length ? beforeQty[i] : cart[i].product.quantity) - cart[i].qty, null),
    ];
    stockCheck.value = pending;
    () async {
      final checked = <StockMove>[];
      for (var i = 0; i < cart.length; i++) {
        int? actual;
        try {
          final p = await _products.doc(cart[i].product.id).get(const GetOptions(source: Source.server));
          actual = (p.data()?['quantity'] as num?)?.toInt();
        } catch (_) {
          actual = null; // offline: can't check now
        }
        final m = pending[i];
        checked.add(StockMove(m.product, m.store, m.before, m.expected, actual));
      }
      stockCheck.value = checked;
    }();

    return Sale.fromMap(saleRef.id, saved, createdAt: DateTime.now());
  }

  /// Refunds [qtyByLine] (sale line index → units). Stock goes back to the same products.
  /// Admin only.
  static Future<void> refund(
    Sale sale, {
    required Map<int, int> qtyByLine,
    required PayMethod method,
    String reason = '',
  }) async {
    final wanted = {
      for (final e in qtyByLine.entries)
        if (e.value > 0) e.key: e.value
    };
    if (wanted.isEmpty) throw StateError('Choose at least one item to refund.');
    final me = currentUser.value;
    final saleRef = col.doc(sale.id);

    await _fs.runTransaction((tx) async {
      final saleSnap = await tx.get(saleRef);
      if (!saleSnap.exists) throw StateError('This sale no longer exists.');
      final live = Sale.fromDoc(saleSnap);
      final productSnaps = <int, DocumentSnapshot<Map<String, dynamic>>>{};
      for (final i in wanted.keys) {
        if (i < 0 || i >= live.lines.length) throw StateError('Unknown item.');
        final line = live.lines[i];
        if (wanted[i]! > line.refundable) {
          throw StateError('Only ${line.refundable} of "${line.name}" can still be refunded.');
        }
        if (line.productId.isNotEmpty) productSnaps[i] = await tx.get(_products.doc(line.productId));
      }

      var total = 0.0;
      final refundLines = <Map<String, dynamic>>[];
      final newLines = [...live.lines];
      for (final i in wanted.keys) {
        final line = live.lines[i];
        final n = wanted[i]!;
        final amount = double.parse((live.paidUnitPrice(line) * n).toStringAsFixed(2));
        total += amount;
        refundLines.add({'index': i, 'productId': line.productId, 'name': line.name, 'qty': n, 'amount': amount});
        newLines[i] = line.withRefunded(line.refundedQty + n);

        final snap = productSnaps[i];
        if (snap != null && snap.exists) {
          final before = (snap.data()?['quantity'] as num?)?.toInt() ?? 0;
          // Back into the batches they came from (the last-taken batch first).
          final back = <BatchTake>[];
          var left = n;
          for (final t in line.batches.reversed) {
            if (left <= 0) break;
            final k = t.qty < left ? t.qty : left;
            back.add(BatchTake(t.code, t.expiry, k));
            left -= k;
          }
          final batches = Batches.add(Batches.fromProductData(snap.data() ?? const <String, dynamic>{}), back);
          tx.update(snap.reference, {
            'quantity': before + n,
            ...Batches.fields(batches, before + n),
            'updatedAt': FieldValue.serverTimestamp(),
            'lastSaleId': sale.id,
          });
          tx.set(
            Audit.col.doc(),
            Audit.entry(
              type: AuditType.refund,
              productId: line.productId,
              productName: line.name,
              sku: line.sku,
              storeId: line.storeId,
              companyId: line.companyId,
              place: PlaceNames(line.storeName, line.companyName),
              before: before,
              after: before + n,
              note: 'Till refund ${live.number}${reason.isEmpty ? '' : ' – $reason'}',
            ),
          );
        }
      }
      if (live.customerId.isNotEmpty && !live.isReserved) {
        tx.set(
          Customers.col.doc(live.customerId),
          {'phoneKey': live.customerId, 'totalSpent': FieldValue.increment(-total), 'updatedAt': FieldValue.serverTimestamp()},
          SetOptions(merge: true),
        );
      }
      final refundedTotal = live.refundedTotal + total;
      final allBack = newLines.every((l) => l.refundable <= 0);
      tx.update(saleRef, {
        'lines': [for (final l in newLines) l.toMap()],
        'refundedTotal': refundedTotal,
        'status': allBack ? 'refunded' : 'partly_refunded',
        'refunds': FieldValue.arrayUnion([
          {
            'at': Timestamp.now(),
            'byId': me?.uid ?? '',
            'byName': _meName(),
            'method': method.name,
            'reason': reason,
            'total': total,
            'lines': refundLines,
          }
        ]),
        'updatedAt': FieldValue.serverTimestamp(),
      });
    });
  }

  /// Sales between [from] and [to], newest first.
  static Stream<List<Sale>> watch({required DateTime from, required DateTime to, int limit = 1000}) => col
      .where('createdAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
      .where('createdAt', isLessThanOrEqualTo: Timestamp.fromDate(to))
      .orderBy('createdAt', descending: true)
      .limit(limit)
      .snapshots()
      .map((s) => s.docs.map(Sale.fromDoc).toList());

  /// The sale with this receipt number (e.g. scanned from a receipt), or null.
  static Future<Sale?> findByNumber(String number) async {
    final snap = await col.where('number', isEqualTo: number.trim()).limit(1).get();
    return snap.docs.isEmpty ? null : Sale.fromDoc(snap.docs.first);
  }

  static Stream<Sale?> watchOne(String id) =>
      col.doc(id).snapshots().map((d) => d.exists ? Sale.fromDoc(d) : null);
}
