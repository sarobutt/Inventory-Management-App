import 'dart:async';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'audit.dart';
import 'auth.dart';

// ---------------- Barcodes ----------------
//
// The same product barcode can be written in different ways:
//   * leading zeros: a scanner may read 0123456789012 where a spreadsheet saved 123456789012
//     (UPC-A vs EAN-13, or Excel dropping the leading 0)
//   * spreadsheet number formats: "8801234567890.0" or "8.80123456789E+12"
// These helpers treat all of those as the same barcode.

/// Tidies a barcode as typed, scanned or imported (spaces removed, Excel number formats undone).
String cleanBarcode(String raw) {
  var s = raw.trim().replaceAll(RegExp(r'\s+'), '');
  final decimal = RegExp(r'^(\d+)\.0+$').firstMatch(s);
  if (decimal != null) return decimal.group(1)!;
  final sci = RegExp(r'^(\d)(?:\.(\d+))?[eE]\+?(\d+)$').firstMatch(s);
  if (sci != null) {
    final digits = sci.group(1)! + (sci.group(2) ?? '');
    final exp = int.parse(sci.group(3)!);
    final decimals = (sci.group(2) ?? '').length;
    // Only when no digits were lost (e.g. 8.801234567890E+12); a rounded value stays as it is.
    if (exp == decimals) s = digits;
  }
  return s;
}

/// Comparison key: numeric barcodes without leading zeros, other codes lower-case.
String barcodeKey(String raw) {
  final s = cleanBarcode(raw).toLowerCase();
  if (RegExp(r'^\d+$').hasMatch(s)) {
    final t = s.replaceFirst(RegExp(r'^0+'), '');
    return t.isEmpty ? '0' : t;
  }
  return s;
}

/// True when two barcodes mean the same product.
bool sameBarcode(String a, String b) {
  final ka = barcodeKey(a);
  return ka.isNotEmpty && ka == barcodeKey(b);
}

/// The spellings a barcode may be stored under (for database lookups; at most 10).
List<String> barcodeVariants(String raw) {
  final clean = cleanBarcode(raw);
  if (clean.isEmpty) return const [];
  final out = <String>{raw.trim(), clean, clean.toUpperCase(), clean.toLowerCase()};
  final key = barcodeKey(clean);
  if (RegExp(r'^\d+$').hasMatch(key)) {
    out.add(key);
    for (final len in [8, 12, 13, 14]) {
      if (key.length < len) out.add(key.padLeft(len, '0'));
    }
  }
  out.removeWhere((s) => s.isEmpty);
  return out.take(10).toList();
}

/// Search box match: name or SKU contains the text, or the text is the same barcode.
bool productMatches(String name, String sku, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  return name.toLowerCase().contains(q) || sku.toLowerCase().contains(q) || sameBarcode(sku, q);
}

// Data structure
//   companies/{id}      name, description
//   stores/{id}         companyId, name, address
//   products/{id}       companyId, storeId, name, sku, retailPrice, quantity, reorderLevel, description
//                       (everyone signed in can READ retailPrice; only admins can change it)
//   productPrices/{id}  cost, wholesale, companyId, storeId   (ADMIN ONLY; same id as the
//                       product, so staff can never read cost or wholesale prices)

// ---------------- Models ----------------

class Company {
  final String id;
  final String name;
  final String description;

  const Company({required this.id, required this.name, required this.description});

  factory Company.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final d = doc.data() ?? const <String, dynamic>{};
    return Company(
      id: doc.id,
      name: (d['name'] as String?) ?? '',
      description: (d['description'] as String?) ?? '',
    );
  }
}

class Store {
  final String id;
  final String companyId;
  final String name;
  final String address;

  const Store({required this.id, required this.companyId, required this.name, required this.address});

  factory Store.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final d = doc.data() ?? const <String, dynamic>{};
    return Store(
      id: doc.id,
      companyId: (d['companyId'] as String?) ?? '',
      name: (d['name'] as String?) ?? '',
      address: (d['address'] as String?) ?? '',
    );
  }
}

/// The three selling prices of a product.
/// Cost and Wholesale: admins only. Retail: visible to everyone. Only admins can change prices.
class Prices {
  final double? cost;
  final double? wholesale;
  final double? retail;

  const Prices({this.cost, this.wholesale, this.retail});

  static const none = Prices();

  bool get isEmpty => retail == null && wholesale == null && cost == null;

  /// Reads the admin-only price record (cost + wholesale).
  factory Prices.fromAdminDoc(Map<String, dynamic>? d) {
    if (d == null) return none;
    double? n(Object? v) => (v as num?)?.toDouble();
    return Prices(cost: n(d['cost']), wholesale: n(d['wholesale']));
  }

  /// Keeps this retail price and takes cost/wholesale from [admin].
  Prices withAdmin(Prices admin) => Prices(cost: admin.cost, wholesale: admin.wholesale, retail: retail);

  Prices get retailOnly => Prices(retail: retail);

  /// Keeps this price where [other] has none (used by imports and barcode fills).
  Prices mergedWith(Prices other) => Prices(
        retail: other.retail ?? retail,
        wholesale: other.wholesale ?? wholesale,
        cost: other.cost ?? cost,
      );
}

/// Stock at or below this level counts as "needs ordering" when a product has no own level.
const int defaultReorderLevel = 5;

/// Shop-wide settings an admin sets once (Firestore: settings/app).
class AppSettings {
  AppSettings._();

  /// Reorder level for products that have none of their own.
  static int reorderLevel = defaultReorderLevel;

  /// True: use [reorderLevel] for every product, ignoring each product's own level.
  static bool reorderForAll = false;

  /// Staff may change an item's price at the till (admins always can).
  static bool staffCanChangePrice = true;

  static void apply(Map<String, dynamic>? d) {
    reorderLevel = (d?['reorderLevel'] as num?)?.toInt() ?? defaultReorderLevel;
    reorderForAll = d?['reorderForAll'] == true;
    staffCanChangePrice = d?['staffCanChangePrice'] != false;
  }
}

class Product {
  final String id;
  final String companyId;
  final String storeId;
  final String name;
  final String sku;

  /// Retail for everyone; cost and wholesale are filled in for admins only.
  final Prices prices;
  final int quantity;

  /// Low-stock alert level for this product (null = use [defaultReorderLevel]).
  final int? reorderLevel;
  final String description;

  /// Batch / lot code printed on the product (letters and numbers), '' if none.
  final String batchCode;

  /// Expiry date of this stock (date only), null if none.
  final DateTime? expiryDate;

  /// Photo version (changes when the photo changes); null = no photo.
  /// The photo itself is in productImages/{id}.
  final int? imageV;
  bool get hasImage => imageV != null;

  /// Whose photo this is: the product itself, or another product with the same barcode
  /// (the same item in a different storage unit), so a photo added once shows everywhere.
  final String? imageOwner;
  String get imageId => imageOwner ?? id;

  Product withDetails({required String batchCode, required DateTime? expiryDate}) => Product(
        id: id,
        companyId: companyId,
        storeId: storeId,
        name: name,
        sku: sku,
        prices: prices,
        quantity: quantity,
        reorderLevel: reorderLevel,
        description: description,
        batchCode: batchCode,
        expiryDate: expiryDate,
        imageV: imageV,
        imageOwner: imageOwner,
      );

  Product withImage(String owner, int v) => Product(
        id: id,
        companyId: companyId,
        storeId: storeId,
        name: name,
        sku: sku,
        prices: prices,
        quantity: quantity,
        reorderLevel: reorderLevel,
        description: description,
        batchCode: batchCode,
        expiryDate: expiryDate,
        imageV: v,
        imageOwner: owner,
      );

  const Product({
    required this.id,
    required this.companyId,
    required this.storeId,
    required this.name,
    required this.sku,
    this.prices = Prices.none,
    required this.quantity,
    this.reorderLevel,
    required this.description,
    this.batchCode = '',
    this.expiryDate,
    this.imageV,
    this.imageOwner,
  });

  /// Expired already (expiry date before today).
  bool get isExpired {
    final e = expiryDate;
    if (e == null) return false;
    final now = DateTime.now();
    return e.isBefore(DateTime(now.year, now.month, now.day));
  }

  int get effectiveReorderLevel =>
      AppSettings.reorderForAll ? AppSettings.reorderLevel : (reorderLevel ?? AppSettings.reorderLevel);

  /// No stock left.
  bool get isOutOfStock => quantity <= 0;

  /// Stock is at or below the reorder level (includes out of stock).
  bool get needsOrdering => quantity <= effectiveReorderLevel;

  /// Short status for tables: "Out of stock", "Needs ordering" or "".
  String get stockStatus => isOutOfStock ? 'Out of stock' : (needsOrdering ? 'Needs ordering' : '');

  /// Stock value at retail price = retail x quantity (0 when no retail price).
  double get value => (prices.retail ?? 0) * quantity;

  Product withPrices(Prices p) => Product(
        id: id,
        companyId: companyId,
        storeId: storeId,
        name: name,
        sku: sku,
        prices: p,
        quantity: quantity,
        reorderLevel: reorderLevel,
        description: description,
        batchCode: batchCode,
        expiryDate: expiryDate,
        imageV: imageV,
        imageOwner: imageOwner,
      );

  factory Product.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final d = doc.data() ?? const <String, dynamic>{};
    // Older versions stored a single 'price'; it becomes the retail price.
    final retail = ((d['retailPrice'] ?? d['price']) as num?)?.toDouble();
    return Product(
      id: doc.id,
      companyId: (d['companyId'] as String?) ?? '',
      storeId: (d['storeId'] as String?) ?? '',
      name: (d['name'] as String?) ?? '',
      sku: (d['sku'] as String?) ?? '',
      prices: retail == null ? Prices.none : Prices(retail: retail),
      quantity: (d['quantity'] as num?)?.toInt() ?? 0,
      reorderLevel: (d['reorderLevel'] as num?)?.toInt(),
      description: (d['description'] as String?) ?? '',
      batchCode: (d['batchCode'] as String?) ?? '',
      expiryDate: d['expiryDate'] is Timestamp ? (d['expiryDate'] as Timestamp).toDate().toLocal() : null,
      imageV: (d['imageV'] as num?)?.toInt(),
    );
  }
}

/// Date as dd/mm/yyyy ('' for null).
String formatDate(DateTime? d) => d == null
    ? ''
    : '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

/// Batch codes: letters and numbers (a dash, slash or dot inside is allowed too).
final RegExp batchCodePattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9\-/.]*$');

/// Firestore value for an expiry date (date only, midday UTC so time zones never shift the day).
Object? expiryValue(DateTime? d) => d == null ? null : Timestamp.fromDate(DateTime.utc(d.year, d.month, d.day, 12));

/// Outcome of [Db.moveProducts].
class MoveResult {
  final int moved;
  final int merged;
  final int skipped;
  const MoveResult({required this.moved, required this.merged, required this.skipped});

  String get summary => [
        if (moved > 0) '$moved moved',
        if (merged > 0) '$merged merged into existing products',
        if (skipped > 0) '$skipped skipped',
      ].join(', ');
}

/// Combines the latest values of two streams (like rxdart's combineLatest2).
Stream<R> combineLatest2<A, B, R>(Stream<A> a, Stream<B> b, R Function(A a, B b) combine) {
  late final StreamController<R> controller;
  StreamSubscription<A>? subA;
  StreamSubscription<B>? subB;
  A? lastA;
  B? lastB;
  var hasA = false, hasB = false;

  void emit() {
    if (hasA && hasB) controller.add(combine(lastA as A, lastB as B));
  }

  controller = StreamController<R>(
    onListen: () {
      subA = a.listen((v) {
        lastA = v;
        hasA = true;
        emit();
      }, onError: controller.addError);
      subB = b.listen((v) {
        lastB = v;
        hasB = true;
        emit();
      }, onError: controller.addError);
    },
    onCancel: () async {
      await subA?.cancel();
      await subB?.cancel();
    },
  );
  return controller.stream;
}

int _byName(String a, String b) => a.toLowerCase().compareTo(b.toLowerCase());

/// One live Firestore listener shared by every screen for the whole session.
///
/// Opening a screen again does NOT read the whole collection again: it gets the latest
/// copy straight away, and only documents that change are read from the server. This keeps
/// the app far below the free plan's 50,000 reads a day.
class _Shared<T> {
  _Shared(this._source);
  final Stream<T> Function() _source;
  StreamSubscription<T>? _sub;
  final StreamController<T> _ctrl = StreamController<T>.broadcast();
  T? _last;
  bool _has = false;
  Object? _error;

  void _start() {
    _sub ??= _source().listen(
      (v) {
        _last = v;
        _has = true;
        _error = null;
        _ctrl.add(v);
      },
      onError: (Object e, StackTrace st) {
        _error = e;
        _ctrl.addError(e, st);
        _sub = null; // Firestore closes a listener after an error: start again next time
      },
      onDone: () => _sub = null,
    );
  }

  Stream<T> get stream {
    _start();
    return Stream<T>.multi((m) {
      if (_has) {
        m.add(_last as T);
      } else if (_error != null) {
        m.addError(_error!);
      }
      final s = _ctrl.stream.listen(m.add, onError: m.addError);
      m.onCancel = s.cancel;
    });
  }

  void reset() {
    _sub?.cancel();
    _sub = null;
    _last = null;
    _has = false;
    _error = null;
  }
}

// ---------------- Firestore CRUD ----------------

class Db {
  Db._();

  static final FirebaseFirestore _fs = FirebaseFirestore.instance;
  static CollectionReference<Map<String, dynamic>> get _companies => _fs.collection('companies');
  static CollectionReference<Map<String, dynamic>> get _stores => _fs.collection('stores');
  static CollectionReference<Map<String, dynamic>> get _products => _fs.collection('products');
  static CollectionReference<Map<String, dynamic>> get _prices => _fs.collection('productPrices');
  static CollectionReference<Map<String, dynamic>> get _images => _fs.collection('productImages');

  // ---------------- product photos ----------------
  //
  // Stored in Firestore (productImages/{productId}: {data: Blob, v}) because Firebase
  // Storage needs the paid plan. Photos are shrunk to ~800 px JPEG (~50–100 KB) when taken.
  // The product doc's imageV says which version is current, so a photo is read from the
  // phone's cache when possible and from the server only after it changes.

  static final Map<String, Uint8List> _imageMemo = {};

  /// The product's photo, or null if it has none (or it cannot be read right now).
  static Future<Uint8List?> productImage(Product p) async {
    final v = p.imageV;
    if (v == null) return null;
    final id = p.imageId;
    final key = '$id@$v';
    final memo = _imageMemo[key];
    if (memo != null) return memo;
    Uint8List? fromSnap(DocumentSnapshot<Map<String, dynamic>> snap) {
      final d = snap.data();
      if (d == null || (d['v'] as num?)?.toInt() != v) return null;
      final data = d['data'];
      return data is Blob ? data.bytes : null;
    }

    Uint8List? bytes;
    try {
      bytes = fromSnap(await _images.doc(id).get(const GetOptions(source: Source.cache)));
    } catch (_) {
      bytes = null; // not cached yet
    }
    if (bytes == null) {
      try {
        bytes = fromSnap(await _images.doc(id).get(const GetOptions(source: Source.server)));
      } catch (_) {
        return null;
      }
    }
    if (bytes != null) {
      if (_imageMemo.length > 300) _imageMemo.clear();
      _imageMemo[key] = bytes;
    }
    return bytes;
  }

  /// Saves (or replaces) a product's photo. [bytes] should already be shrunk (≤ 900 KB).
  static Future<void> setProductImage(String productId, Uint8List bytes) async {
    if (bytes.length > 900 * 1024) throw StateError('Photo is too large – please choose a smaller one.');
    final v = DateTime.now().millisecondsSinceEpoch;
    final batch = _fs.batch();
    batch.set(_images.doc(productId), {'data': Blob(bytes), 'v': v, 'updatedAt': FieldValue.serverTimestamp()});
    batch.update(_products.doc(productId), {'imageV': v, 'updatedAt': FieldValue.serverTimestamp()});
    await batch.commit();
  }

  /// Removes a photo ([productId] = the product that owns it, see Product.imageId).
  static Future<void> removeProductImage(String productId) async {
    final batch = _fs.batch();
    batch.delete(_images.doc(productId));
    batch.update(_products.doc(productId), {'imageV': FieldValue.delete(), 'updatedAt': FieldValue.serverTimestamp()});
    await batch.commit();
  }

  static bool get _isAdmin => currentUser.value?.isAdmin ?? false;

  /// Pulls the latest data from the server (used by pull-to-refresh).
  /// Throws if the device is offline.
  /// Pull-to-refresh. The lists are already live (they update by themselves), so this no
  /// longer re-reads every document – that used up the free daily allowance quickly.
  static Future<void> refresh() async {
    await Future<void>.delayed(const Duration(milliseconds: 400));
  }

  // ---- one shared live listener per collection (see _Shared) ----
  static final _allCompanies = _Shared<List<Company>>(() => _companies.snapshots().map((s) {
        final list = s.docs.map(Company.fromDoc).toList();
        list.sort((a, b) => _byName(a.name, b.name));
        return list;
      }));
  static final _allStores = _Shared<List<Store>>(() => _stores.snapshots().map((s) {
        final list = s.docs.map(Store.fromDoc).toList();
        list.sort((a, b) => _byName(a.name, b.name));
        return list;
      }));
  static final _allProducts = _Shared<List<Product>>(() => _products.snapshots().map((s) {
        final list = _sharePhotos(s.docs.map(Product.fromDoc).toList());
        list.sort((a, b) => _byName(a.name, b.name));
        return list;
      }));

  /// Products with the same barcode are the same item in different storage units: give
  /// the ones without a photo the newest photo of any of them (no extra reads or writes).
  /// (Batch code and expiry date are NOT shared: each storage unit keeps its own, because
  /// different deliveries of the same product have different batches.)
  static List<Product> _sharePhotos(List<Product> list) => _sharePhotosOnly(list);

  static List<Product> _sharePhotosOnly(List<Product> list) {
    final best = <String, Product>{};
    for (final p in list) {
      final v = p.imageV;
      if (v == null || p.sku.trim().isEmpty) continue;
      final k = barcodeKey(p.sku);
      final cur = best[k];
      if (cur == null || v > (cur.imageV ?? 0)) best[k] = p;
    }
    if (best.isEmpty) return list;
    return [
      for (final p in list)
        if (p.imageV == null && p.sku.trim().isNotEmpty && best.containsKey(barcodeKey(p.sku)))
          p.withImage(best[barcodeKey(p.sku)]!.id, best[barcodeKey(p.sku)]!.imageV!)
        else
          p,
    ];
  }

  static final _settings = _Shared<Map<String, dynamic>>(
      () => _fs.collection('settings').doc('app').snapshots().map((d) {
            final data = d.data() ?? const <String, dynamic>{};
            AppSettings.apply(data);
            return data;
          }).transform(StreamTransformer<Map<String, dynamic>, Map<String, dynamic>>.fromHandlers(
            // If settings can't be read (e.g. rules not published yet), use the defaults
            // rather than stopping the product lists from loading.
            handleError: (e, st, sink) {
              AppSettings.apply(null);
              sink.add(const <String, dynamic>{});
            },
          )));

  /// Shop-wide settings (reorder level …); also keeps [AppSettings] up to date.
  static Stream<Map<String, dynamic>> watchSettings() => _settings.stream;

  static Future<void> saveSettings({
    required int reorderLevel,
    required bool reorderForAll,
    required bool staffCanChangePrice,
  }) =>
      _fs.collection('settings').doc('app').set({
        'reorderLevel': reorderLevel,
        'reorderForAll': reorderForAll,
        'staffCanChangePrice': staffCanChangePrice,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
  static final _allPrices = _Shared<Map<String, Prices>>(
      () => _prices.snapshots().map((s) => {for (final d in s.docs) d.id: Prices.fromAdminDoc(d.data())}));

  /// Call when the signed-in user changes (admin and staff see different prices).
  static void resetCache() {
    _allCompanies.reset();
    _allStores.reset();
    _allProducts.reset();
    _allPrices.reset();
    _settings.reset();
  }

  /// Deletes many documents safely (Firestore batches are limited to 500 writes).
  static Future<void> _deleteAll(List<DocumentReference<Map<String, dynamic>>> refs) async {
    for (var i = 0; i < refs.length; i += 450) {
      final batch = _fs.batch();
      for (final r in refs.skip(i).take(450)) {
        batch.delete(r);
      }
      await batch.commit();
    }
  }

  // ----- Companies -----

  static Stream<List<Company>> watchCompanies() => _allCompanies.stream;

  static Stream<Company?> watchCompany(String id) =>
      _companies.doc(id).snapshots().map((d) => d.exists ? Company.fromDoc(d) : null);

  static Future<void> createCompany({required String name, required String description}) =>
      _companies.add({
        'name': name,
        'description': description,
        'createdAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      });

  static Future<void> updateCompany(String id, {required String name, required String description}) =>
      _companies.doc(id).update({
        'name': name,
        'description': description,
        'updatedAt': FieldValue.serverTimestamp(),
      });

  /// Records a 'delete' audit entry for each product that still had stock.
  static Future<void> _auditDeletedProducts(List<QueryDocumentSnapshot<Map<String, dynamic>>> docs, String note) async {
    final entries = <Map<String, dynamic>>[];
    for (final d in docs) {
      final p = Product.fromDoc(d);
      if (p.quantity == 0) continue;
      final place = await Audit.names(p.storeId, p.companyId);
      entries.add(Audit.entry(
        type: AuditType.delete,
        productId: p.id,
        productName: p.name,
        sku: p.sku,
        storeId: p.storeId,
        companyId: p.companyId,
        place: place,
        before: p.quantity,
        after: 0,
        note: note,
      ));
    }
    for (var i = 0; i < entries.length; i += 450) {
      final batch = _fs.batch();
      for (final e in entries.skip(i).take(450)) {
        batch.set(Audit.col.doc(), e);
      }
      await batch.commit();
    }
  }

  /// Deletes the company together with all of its stores, products and prices.
  static Future<void> deleteCompany(String id) async {
    final products = await _products.where('companyId', isEqualTo: id).get();
    final stores = await _stores.where('companyId', isEqualTo: id).get();
    await _auditDeletedProducts(products.docs, 'Company deleted');
    await _deleteAll([
      ...products.docs.map((d) => _prices.doc(d.id)),
      ...products.docs.map((d) => d.reference),
      ...stores.docs.map((d) => d.reference),
      _companies.doc(id),
    ]);
  }

  // ----- Stores -----

  /// Live list of stores, optionally only for one company.
  static Stream<List<Store>> watchStores({String? companyId}) {
    final all = _allStores.stream;
    if (companyId == null) return all;
    return all.map((list) => [for (final s in list) if (s.companyId == companyId) s]);
  }

  static Stream<Store?> watchStore(String id) =>
      _stores.doc(id).snapshots().map((d) => d.exists ? Store.fromDoc(d) : null);

  static Future<void> createStore(String companyId, {required String name, required String address}) =>
      _stores.add({
        'companyId': companyId,
        'name': name,
        'address': address,
        'createdAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      });

  static Future<void> updateStore(String id, {required String name, required String address}) =>
      _stores.doc(id).update({
        'name': name,
        'address': address,
        'updatedAt': FieldValue.serverTimestamp(),
      });

  /// Deletes the store together with all of its products and their prices.
  static Future<void> deleteStore(String id) async {
    final products = await _products.where('storeId', isEqualTo: id).get();
    await _auditDeletedProducts(products.docs, 'Store deleted');
    await _deleteAll([
      ...products.docs.map((d) => _prices.doc(d.id)),
      ...products.docs.map((d) => d.reference),
      _stores.doc(id),
    ]);
  }

  // ----- Products -----

  /// Live list of products, optionally only for one company or one store.
  /// For admins each product also carries its three prices.
  static Stream<List<Product>> watchProducts({String? companyId, String? storeId}) {
    // All screens share one live list of products (and, for admins, one of prices);
    // a store's or company's products are picked out of it here, without extra reads.
    bool keep(Product p) =>
        storeId != null ? p.storeId == storeId : (companyId == null || p.companyId == companyId);
    // Re-emitted when the shop settings change too (reorder level), so screens update.
    final products = combineLatest2<List<Product>, Map<String, dynamic>, List<Product>>(
      _allProducts.stream,
      _settings.stream,
      (list, _) => [for (final p in list) if (keep(p)) p],
    );
    if (!_isAdmin) {
      // Staff: retail price only.
      return products.map((list) => [for (final p in list) p.withPrices(p.prices.retailOnly)]);
    }
    return combineLatest2<List<Product>, Map<String, Prices>, List<Product>>(
      products,
      _allPrices.stream,
      (list, priceMap) => [for (final p in list) p.withPrices(p.prices.withAdmin(priceMap[p.id] ?? Prices.none))],
    );
  }

  /// Admin: the cost and wholesale prices of one product.
  static Future<Prices> getAdminPrices(String productId) async =>
      Prices.fromAdminDoc((await _prices.doc(productId).get()).data());

  static Map<String, dynamic> _priceDoc(Prices prices, String companyId, String storeId) => {
        'wholesale': prices.wholesale,
        'cost': prices.cost,
        'companyId': companyId,
        'storeId': storeId,
        'updatedAt': FieldValue.serverTimestamp(),
      };

  /// Creates a product and returns its id.
  static Future<String> createProduct({
    required String companyId,
    required String storeId,
    required String name,
    required String sku,
    required Prices prices,
    required int quantity,
    required int? reorderLevel,
    required String description,
    String batchCode = '',
    DateTime? expiryDate,
  }) async {
    final ref = _products.doc();
    final place = await Audit.names(storeId, companyId);
    final batch = _fs.batch();
    batch.set(ref, {
      'companyId': companyId,
      'storeId': storeId,
      'name': name,
      'sku': sku,
      'retailPrice': prices.retail,
      'quantity': quantity,
      'reorderLevel': reorderLevel,
      'description': description,
      'batchCode': batchCode.trim(),
      'expiryDate': expiryValue(expiryDate),
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    });
    batch.set(_prices.doc(ref.id), _priceDoc(prices, companyId, storeId));
    batch.set(
      Audit.col.doc(),
      Audit.entry(
        type: AuditType.create,
        productId: ref.id,
        productName: name,
        sku: sku,
        storeId: storeId,
        companyId: companyId,
        place: place,
        before: 0,
        after: quantity,
      ),
    );
    await batch.commit();
    return ref.id;
  }

  /// Saves a product. The same product in the company's other storage units (same barcode)
  /// gets the same name, prices, description, batch code and expiry date – each keeps its own
  /// stock. Returns how many other storage units were updated.
  static Future<int> updateProduct(
    String id, {
    required String companyId,
    required String storeId,
    required String name,
    required String sku,
    required Prices prices,
    required int quantity,
    required int previousQuantity,
    required int? reorderLevel,
    required String description,
    String batchCode = '',
    DateTime? expiryDate,
  }) async {
    final place = quantity != previousQuantity ? await Audit.names(storeId, companyId) : null;
    final batch = _fs.batch();
    batch.update(_products.doc(id), {
      'name': name,
      'sku': sku,
      'retailPrice': prices.retail,
      'price': FieldValue.delete(), // old single-price field, replaced by retailPrice
      'quantity': quantity,
      'reorderLevel': reorderLevel,
      'description': description,
      'batchCode': batchCode.trim(),
      'expiryDate': expiryValue(expiryDate),
      'updatedAt': FieldValue.serverTimestamp(),
    });
    batch.set(_prices.doc(id), _priceDoc(prices, companyId, storeId));

    // Same product (same barcode, same company) in other storage units.
    var synced = 0;
    final variants = barcodeVariants(sku);
    if (variants.isNotEmpty) {
      final twins = await _products.where('sku', whereIn: variants).limit(50).get();
      for (final d in twins.docs) {
        final data = d.data();
        if (d.id == id || data['companyId'] != companyId) continue;
        batch.update(d.reference, {
          'name': name,
          'retailPrice': prices.retail,
          'description': description,
          // batch code + expiry stay as they are: each unit has its own delivery/batch
          'updatedAt': FieldValue.serverTimestamp(),
        });
        batch.set(_prices.doc(d.id), _priceDoc(prices, companyId, (data['storeId'] as String?) ?? ''));
        synced++;
      }
    }

    if (place != null) {
      batch.set(
        Audit.col.doc(),
        Audit.entry(
          type: AuditType.edit,
          productId: id,
          productName: name,
          sku: sku,
          storeId: storeId,
          companyId: companyId,
          place: place,
          before: previousQuantity,
          after: quantity,
          note: 'Quantity changed in the product form',
        ),
      );
    }
    await batch.commit();
    return synced;
  }

  /// Admin, once per app start: renames the old single 'price' field to 'retailPrice'.
  static Future<int> migrateLegacyPrices() async {
    if (!_isAdmin) return 0;
    final snap = await _products.where('price', isGreaterThanOrEqualTo: 0).get();
    final docs = snap.docs.where((d) => d.data()['price'] is num).toList();
    for (var i = 0; i < docs.length; i += 400) {
      final batch = _fs.batch();
      for (final d in docs.skip(i).take(400)) {
        final data = d.data();
        batch.update(d.reference, {
          if (data['retailPrice'] == null) 'retailPrice': (data['price'] as num).toDouble(),
          'price': FieldValue.delete(),
        });
      }
      await batch.commit();
    }
    return docs.length;
  }

  /// Stock counting: add or subtract units. Never goes below zero.
  static Future<void> adjustQuantity(Product product, int delta) async {
    final ref = _products.doc(product.id);
    final place = await Audit.names(product.storeId, product.companyId);
    await _fs.runTransaction((tx) async {
      final snap = await tx.get(ref);
      if (!snap.exists) return;
      final current = (snap.data()?['quantity'] as num?)?.toInt() ?? 0;
      final next = current + delta < 0 ? 0 : current + delta;
      if (next == current) return;
      tx.update(ref, {'quantity': next, 'updatedAt': FieldValue.serverTimestamp()});
      tx.set(
        Audit.col.doc(),
        Audit.entry(
          type: AuditType.adjust,
          productId: product.id,
          productName: (snap.data()?['name'] as String?) ?? product.name,
          sku: (snap.data()?['sku'] as String?) ?? product.sku,
          storeId: product.storeId,
          companyId: product.companyId,
          place: place,
          before: current,
          after: next,
        ),
      );
    });
  }

  static Future<void> deleteProduct(Product product) async {
    final place = await Audit.names(product.storeId, product.companyId);
    final batch = _fs.batch();
    batch.delete(_prices.doc(product.id));
    batch.delete(_products.doc(product.id));
    if (product.hasImage && product.imageId == product.id) batch.delete(_images.doc(product.id));
    batch.set(
      Audit.col.doc(),
      Audit.entry(
        type: AuditType.delete,
        productId: product.id,
        productName: product.name,
        sku: product.sku,
        storeId: product.storeId,
        companyId: product.companyId,
        place: place,
        before: product.quantity,
        after: 0,
      ),
    );
    return batch.commit();
  }

  /// Batch code / expiry for a unit that receives stock from [src]. Null = nothing to change.
  /// The unit has none → it takes the incoming ones. Different batches → the one that
  /// expires first is kept (the other batch is named in the stock history note).
  static ({Map<String, dynamic> fields, String note})? _mergedBatch(
      Map<String, dynamic> src, Map<String, dynamic>? dst) {
    if (dst == null) return null;
    final sBatch = ((src['batchCode'] as String?) ?? '').trim();
    final dBatch = ((dst['batchCode'] as String?) ?? '').trim();
    final sExp = src['expiryDate'] is Timestamp ? (src['expiryDate'] as Timestamp).toDate() : null;
    final dExp = dst['expiryDate'] is Timestamp ? (dst['expiryDate'] as Timestamp).toDate() : null;
    if (sBatch.isEmpty && sExp == null) return null; // incoming stock has no details
    if (dBatch.isEmpty && dExp == null) {
      return (fields: {'batchCode': sBatch, 'expiryDate': src['expiryDate']}, note: '');
    }
    final same = sBatch.toUpperCase() == dBatch.toUpperCase() &&
        (sExp == null || dExp == null || sExp.isAtSameMomentAs(dExp));
    if (same) {
      // Same batch: just fill in whatever the unit was missing.
      final fill = <String, dynamic>{
        if (dBatch.isEmpty && sBatch.isNotEmpty) 'batchCode': sBatch,
        if (dExp == null && sExp != null) 'expiryDate': src['expiryDate'],
      };
      return fill.isEmpty ? null : (fields: fill, note: '');
    }
    String label(String b, DateTime? e) =>
        [if (b.isNotEmpty) 'batch $b', if (e != null) 'exp ${formatDate(e.toLocal())}'].join(' ');
    final incomingFirst = sExp != null && (dExp == null || sExp.isBefore(dExp));
    if (incomingFirst) {
      return (
        fields: {'batchCode': sBatch, 'expiryDate': src['expiryDate']},
        note: ' – now ${label(sBatch, sExp)} (was ${label(dBatch, dExp)})',
      );
    }
    return (fields: const <String, dynamic>{}, note: ' – kept ${label(dBatch, dExp)}; moved stock was ${label(sBatch, sExp)}');
  }

  /// Moves products to [target] (and its company). Prices, reorder level and pending
  /// staff requests move too, and the stock movement is recorded in the audit.
  ///
  /// [quantities] (product id → units) moves only part of a product's stock. The rest
  /// stays in the current store with its pending requests; the moved units join the same
  /// barcode in [target], or become a copy of the product there (same prices and details).
  /// Products not in the map, or with an amount at or above their stock, move completely.
  ///
  /// If the target store already has a product with the same SKU:
  ///  - [mergeDuplicates] true  → the stock is added to that product (and a full move removes this one);
  ///  - [mergeDuplicates] false → the product is skipped.
  static Future<MoveResult> moveProducts(
    List<Product> products,
    Store target, {
    required bool mergeDuplicates,
    Map<String, int>? quantities,
  }) async {
    var moved = 0, merged = 0, skipped = 0;
    final to = await Audit.names(target.id, target.companyId);

    for (final p in products) {
      final wanted = quantities?[p.id];
      if (p.storeId == target.id || (wanted != null && wanted <= 0)) {
        skipped++;
        continue;
      }
      final from = await Audit.names(p.storeId, p.companyId);
      final note = 'Moved from ${from.storeName} (${from.companyName}) to ${to.storeName} (${to.companyName})';
      final duplicate = await findInStoreBySku(target.id, p.sku);
      final pendingReqs = await _fs
          .collection('stockRequests')
          .where('productId', isEqualTo: p.id)
          .where('status', isEqualTo: 'pending')
          .get();

      if (duplicate != null && !mergeDuplicates) {
        skipped++;
        continue;
      }

      final done = await _fs.runTransaction<bool>((tx) async {
        // All reads first (Firestore transactions need reads before writes).
        final srcRef = _products.doc(p.id);
        final srcSnap = await tx.get(srcRef);
        if (!srcSnap.exists) return false;
        final src = srcSnap.data()!;
        final qty = (src['quantity'] as num?)?.toInt() ?? 0;
        final dstRef = duplicate == null ? null : _products.doc(duplicate.id);
        final dstSnap = dstRef == null ? null : await tx.get(dstRef);
        if (dstSnap != null && !dstSnap.exists) return false;
        final dstBefore = (dstSnap?.data()?['quantity'] as num?)?.toInt() ?? 0;
        // Batch / expiry travel with the stock. Merging into a unit with a different batch:
        // keep the one that expires first (so the older stock is sold first).
        final keep = _mergedBatch(src, dstSnap?.data());

        // Part of the stock (checked against the live count, not the one on screen).
        final amount = wanted != null && wanted < qty ? wanted : qty;
        final partial = amount < qty;
        final priceSnap = partial && dstRef == null ? await tx.get(_prices.doc(p.id)) : null;
        final imageSnap =
            partial && dstRef == null && src['imageV'] != null ? await tx.get(_images.doc(p.id)) : null;

        if (partial) {
          // ---- move some units; the product and its requests stay here ----
          final left = qty - amount;
          final partNote = '$note ($amount of $qty units)';
          tx.update(srcRef, {'quantity': left, 'updatedAt': FieldValue.serverTimestamp()});
          tx.set(Audit.col.doc(), Audit.entry(
            type: AuditType.move, productId: p.id, productName: p.name, sku: p.sku,
            storeId: p.storeId, companyId: p.companyId, place: from,
            before: qty, after: left, note: partNote,
          ));
          if (dstRef != null) {
            tx.update(dstRef, {'quantity': dstBefore + amount, ...?keep?.fields, 'updatedAt': FieldValue.serverTimestamp()});
            tx.set(Audit.col.doc(), Audit.entry(
              type: AuditType.move, productId: duplicate!.id, productName: duplicate.name, sku: duplicate.sku,
              storeId: target.id, companyId: target.companyId, place: to,
              before: dstBefore, after: dstBefore + amount, note: '$partNote (merged)${keep?.note ?? ''}',
            ));
          } else {
            // Same product in the new store: copy its details and admin prices.
            final newRef = _products.doc();
            final hasPhoto = imageSnap != null && imageSnap.exists;
            tx.set(newRef, {
              ...src,
              'storeId': target.id,
              'companyId': target.companyId,
              'quantity': amount,
              if (!hasPhoto) 'imageV': null,
              'createdAt': FieldValue.serverTimestamp(),
              'updatedAt': FieldValue.serverTimestamp(),
            });
            if (hasPhoto) tx.set(_images.doc(newRef.id), imageSnap!.data()!);
            tx.set(_prices.doc(newRef.id), {
              ...?priceSnap?.data(),
              'storeId': target.id,
              'companyId': target.companyId,
              'updatedAt': FieldValue.serverTimestamp(),
            });
            tx.set(Audit.col.doc(), Audit.entry(
              type: AuditType.move, productId: newRef.id, productName: p.name, sku: p.sku,
              storeId: target.id, companyId: target.companyId, place: to,
              before: 0, after: amount, note: partNote,
            ));
          }
        } else if (dstRef != null) {
          // ---- merge into the existing product in the target store ----
          tx.update(dstRef, {'quantity': dstBefore + qty, ...?keep?.fields, 'updatedAt': FieldValue.serverTimestamp()});
          tx.delete(_prices.doc(p.id));
          tx.delete(srcRef);
          for (final r in pendingReqs.docs) {
            tx.update(r.reference, {
              'productId': duplicate!.id,
              'productName': duplicate.name,
              'storeId': target.id,
              'storeName': to.storeName,
              'companyId': target.companyId,
            });
          }
          if (qty != 0) {
            tx.set(Audit.col.doc(), Audit.entry(
              type: AuditType.move, productId: p.id, productName: p.name, sku: p.sku,
              storeId: p.storeId, companyId: p.companyId, place: from,
              before: qty, after: 0, note: '$note (merged into existing product)',
            ));
            tx.set(Audit.col.doc(), Audit.entry(
              type: AuditType.move, productId: duplicate!.id, productName: duplicate.name, sku: duplicate.sku,
              storeId: target.id, companyId: target.companyId, place: to,
              before: dstBefore, after: dstBefore + qty, note: '$note (merged)${keep?.note ?? ''}',
            ));
          }
        } else {
          // ---- plain move of the whole product ----
          tx.update(srcRef, {
            'storeId': target.id,
            'companyId': target.companyId,
            'updatedAt': FieldValue.serverTimestamp(),
          });
          tx.set(_prices.doc(p.id), {'storeId': target.id, 'companyId': target.companyId}, SetOptions(merge: true));
          for (final r in pendingReqs.docs) {
            tx.update(r.reference, {
              'storeId': target.id,
              'storeName': to.storeName,
              'companyId': target.companyId,
            });
          }
          if (qty != 0) {
            tx.set(Audit.col.doc(), Audit.entry(
              type: AuditType.move, productId: p.id, productName: p.name, sku: p.sku,
              storeId: p.storeId, companyId: p.companyId, place: from,
              before: qty, after: 0, note: note,
            ));
            tx.set(Audit.col.doc(), Audit.entry(
              type: AuditType.move, productId: p.id, productName: p.name, sku: p.sku,
              storeId: target.id, companyId: target.companyId, place: to,
              before: 0, after: qty, note: note,
            ));
          }
        }
        return true;
      });
      if (!done) {
        skipped++;
      } else if (duplicate != null) {
        merged++;
      } else {
        moved++;
      }
    }
    return MoveResult(moved: moved, merged: merged, skipped: skipped);
  }

  /// The product in [storeId] with this exact SKU/barcode, if any (used to prevent duplicates).
  static Future<Product?> findInStoreBySku(String storeId, String sku) async {
    final variants = barcodeVariants(sku);
    if (variants.isEmpty) return null;
    final snap = await _products.where('storeId', isEqualTo: storeId).where('sku', whereIn: variants).limit(1).get();
    return snap.docs.isEmpty ? null : Product.fromDoc(snap.docs.first);
  }

  /// Attaches a scanned barcode to an existing product (e.g. one imported without barcodes).
  static Future<void> setSku(String productId, String sku) =>
      _products.doc(productId).update({'sku': cleanBarcode(sku), 'updatedAt': FieldValue.serverTimestamp()});

  /// Products (in any store) with this SKU/barcode (leading zeros and spreadsheet formats ignored).
  static Future<List<Product>> findBySku(String sku) async {
    final variants = barcodeVariants(sku);
    if (variants.isEmpty) return const [];
    final snap = await _products.where('sku', whereIn: variants).limit(20).get();
    return snap.docs.map(Product.fromDoc).toList();
  }
}
