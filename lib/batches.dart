import 'package:cloud_firestore/cloud_firestore.dart';

/// One batch (lot) of a product in a storage unit: its code, expiry date and how many units.
///
/// A product keeps a list of batches in the field `batches`. The product's `quantity` is
/// still the real stock count; units not in any batch are "no batch". The batch that
/// expires first is also written to the old `batchCode` / `expiryDate` fields, so
/// everything that shows one batch shows the one to sell first.
class Batch {
  final String code; // '' = no batch code (only an expiry date)
  final DateTime? expiry; // date only, local
  final int qty;

  const Batch(this.code, this.expiry, this.qty);

  Batch withQty(int q) => Batch(code, expiry, q);

  /// Same batch = same code (ignoring case) and same expiry day.
  bool sameAs(String otherCode, DateTime? otherExpiry) =>
      code.toUpperCase() == otherCode.trim().toUpperCase() && _sameDay(expiry, otherExpiry);

  /// "6464 · exp 03/2027" style label.
  String get label {
    final parts = <String>[
      if (code.isNotEmpty) code,
      if (expiry != null) 'exp ${_fmt(expiry!)}',
    ];
    return parts.isEmpty ? 'No batch' : parts.join(' · ');
  }

  Map<String, dynamic> toMap() => {
        'code': code,
        'expiry': expiry == null ? null : _stamp(expiry!),
        'qty': qty,
      };

  static Batch? fromMap(Object? m) {
    if (m is! Map) return null;
    final e = m['expiry'];
    return Batch(
      ((m['code'] as String?) ?? '').trim(),
      e is Timestamp ? _day(e.toDate().toLocal()) : null,
      (m['qty'] as num?)?.toInt() ?? 0,
    );
  }
}

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);
// Saved at 12:00 UTC so the date is the same in Qatar and the UK.
Timestamp _stamp(DateTime d) => Timestamp.fromDate(DateTime.utc(d.year, d.month, d.day, 12));
bool _sameDay(DateTime? a, DateTime? b) =>
    (a == null && b == null) || (a != null && b != null && a.year == b.year && a.month == b.month && a.day == b.day);
String _fmt(DateTime d) => '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

/// Units taken from one batch (for sale lines, orders and moves).
class BatchTake {
  final String code;
  final DateTime? expiry;
  final int qty;
  const BatchTake(this.code, this.expiry, this.qty);

  String get label => Batch(code, expiry, qty).label;

  Map<String, dynamic> toMap() => Batch(code, expiry, qty).toMap();
  static BatchTake? fromMap(Object? m) {
    final b = Batch.fromMap(m);
    return b == null ? null : BatchTake(b.code, b.expiry, b.qty);
  }

  static List<BatchTake> listFrom(Object? v) =>
      [for (final m in (v is List ? v : const [])) BatchTake.fromMap(m)].whereType<BatchTake>().toList();
}

class Batches {
  Batches._();

  /// The batches saved on a product document (old products: their single batch code /
  /// expiry date, holding all the stock).
  static List<Batch> fromProductData(Map<String, dynamic> d) {
    final qty = (d['quantity'] as num?)?.toInt() ?? 0;
    final raw = d['batches'];
    if (raw is List) {
      final list = normalize([for (final m in raw) Batch.fromMap(m)].whereType<Batch>().toList(), qty);
      // An empty list next to a batch code / expiry means the code was typed in on an older
      // version of the app (it only knew the single fields): use that batch for all stock.
      if (list.isNotEmpty) return list;
    }
    final code = ((d['batchCode'] as String?) ?? '').trim();
    final e = d['expiryDate'];
    final exp = e is Timestamp ? _day(e.toDate().toLocal()) : null;
    if (code.isEmpty && exp == null) return const [];
    return normalize([Batch(code, exp, qty)], qty);
  }

  /// Merges equal batches, drops empty ones, sorts (expires first → first) and makes sure
  /// the batches never hold more than the product's stock: if the stock went down without
  /// saying which batch (a stock request, an import, a manual count), the units come off the
  /// batch that expires first.
  static List<Batch> normalize(List<Batch> list, int stock) {
    final merged = <Batch>[];
    for (final b in list) {
      if (b.qty <= 0) continue;
      final i = merged.indexWhere((m) => m.sameAs(b.code, b.expiry));
      if (i >= 0) {
        merged[i] = merged[i].withQty(merged[i].qty + b.qty);
      } else {
        merged.add(Batch(b.code.trim(), b.expiry == null ? null : _day(b.expiry!), b.qty));
      }
    }
    merged.sort(_order);
    var over = merged.fold<int>(0, (a, b) => a + b.qty) - (stock < 0 ? 0 : stock);
    for (var i = 0; i < merged.length && over > 0; i++) {
      final cut = merged[i].qty < over ? merged[i].qty : over;
      merged[i] = merged[i].withQty(merged[i].qty - cut);
      over -= cut;
    }
    return [for (final b in merged) if (b.qty > 0) b];
  }

  /// Expires first first; no expiry last; then by code.
  static int _order(Batch a, Batch b) {
    if (a.expiry != null && b.expiry != null) {
      final c = a.expiry!.compareTo(b.expiry!);
      if (c != 0) return c;
    } else if (a.expiry != null) {
      return -1;
    } else if (b.expiry != null) {
      return 1;
    }
    return a.code.toUpperCase().compareTo(b.code.toUpperCase());
  }

  static int total(List<Batch> list) => list.fold(0, (a, b) => a + b.qty);

  /// Takes [n] units: first from the batch with code [prefer] (if given), then from the
  /// batch that expires first, then from "no batch" stock. Returns the batches left and
  /// what was taken (units from "no batch" are not listed).
  static (List<Batch>, List<BatchTake>) take(List<Batch> list, int n, {String? prefer}) {
    final left = [...list];
    final taken = <BatchTake>[];
    var need = n;
    void from(int i) {
      if (need <= 0 || left[i].qty <= 0) return;
      final t = left[i].qty < need ? left[i].qty : need;
      left[i] = left[i].withQty(left[i].qty - t);
      taken.add(BatchTake(left[i].code, left[i].expiry, t));
      need -= t;
    }

    final p = (prefer ?? '').trim().toUpperCase();
    if (p.isNotEmpty) {
      for (var i = 0; i < left.length; i++) {
        if (left[i].code.toUpperCase() == p) from(i);
      }
    }
    for (var i = 0; i < left.length; i++) {
      from(i);
    }
    return ([for (final b in left) if (b.qty > 0) b], taken);
  }

  /// Puts units back / adds a delivery: [adds] join their batch (or start a new one).
  static List<Batch> add(List<Batch> list, Iterable<BatchTake> adds) {
    final out = [...list];
    for (final a in adds) {
      if (a.qty <= 0) continue;
      final i = out.indexWhere((b) => b.sameAs(a.code, a.expiry));
      if (i >= 0) {
        out[i] = out[i].withQty(out[i].qty + a.qty);
      } else {
        out.add(Batch(a.code.trim(), a.expiry, a.qty));
      }
    }
    out.sort(_order);
    return out;
  }

  /// Fields to save on the product: the list, plus the batch to sell first in the old
  /// single batchCode / expiryDate fields.
  static Map<String, dynamic> fields(List<Batch> list, int stock) {
    final n = normalize(list, stock);
    final first = n.isEmpty ? null : n.first;
    return {
      'batches': [for (final b in n) b.toMap()],
      'batchCode': first?.code ?? '',
      'expiryDate': first?.expiry == null ? null : _stamp(first!.expiry!),
    };
  }

  /// "6464 ×3 (exp 01/03/2027); 6469 ×15 (exp 01/09/2027)" for tables and exports.
  static String summary(List<Batch> list) => list
      .map((b) => '${b.code.isEmpty ? 'No code' : b.code} ×${b.qty}${b.expiry == null ? '' : ' (exp ${_fmt(b.expiry!)})'}')
      .join('; ');

  /// Units taken per batch, joined into one list (same batch added up).
  static List<BatchTake> combine(Iterable<BatchTake> list) {
    final out = <BatchTake>[];
    for (final t in list) {
      final i = out.indexWhere((o) => Batch(o.code, o.expiry, 0).sameAs(t.code, t.expiry));
      if (i >= 0) {
        out[i] = BatchTake(t.code, t.expiry, out[i].qty + t.qty);
      } else {
        out.add(t);
      }
    }
    return out;
  }
}
