import 'package:cloud_firestore/cloud_firestore.dart';

// =====================================================================
//  Customers (saved from the till)
//
//  customers/{phoneKey}      phoneKey = the phone number's digits (Qatar +974 removed)
//    name, phone, phoneKey
//    visits, totalSpent       (till sales; reserved stock is not money spent)
//    firstVisitAt, lastVisitAt, updatedAt
//
//  The phone number identifies a customer: the same number again = an existing customer.
// =====================================================================

/// The phone number as digits only, so "+974 5555 1234", "0097455551234" and "55551234"
/// are the same customer. '' if it's too short to be a phone number.
String phoneKey(String raw) {
  var d = raw.replaceAll(RegExp(r'\D'), '');
  if (d.startsWith('00')) d = d.substring(2);
  if (d.startsWith('974') && d.length > 8) d = d.substring(3); // Qatar country code
  return d.length >= 6 ? d : '';
}

class Customer {
  final String id; // = phoneKey
  final String name;
  final String phone;
  final int visits;
  final double totalSpent;
  final DateTime? firstVisitAt;
  final DateTime? lastVisitAt;

  const Customer({
    required this.id,
    required this.name,
    required this.phone,
    this.visits = 0,
    this.totalSpent = 0,
    this.firstVisitAt,
    this.lastVisitAt,
  });

  factory Customer.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final d = doc.data() ?? const <String, dynamic>{};
    DateTime? t(Object? v) => v is Timestamp ? v.toDate() : null;
    return Customer(
      id: doc.id,
      name: (d['name'] as String?) ?? '',
      phone: (d['phone'] as String?) ?? doc.id,
      visits: (d['visits'] as num?)?.toInt() ?? 0,
      totalSpent: (d['totalSpent'] as num?)?.toDouble() ?? 0,
      firstVisitAt: t(d['firstVisitAt']),
      lastVisitAt: t(d['lastVisitAt']),
    );
  }
}

class Customers {
  Customers._();

  static CollectionReference<Map<String, dynamic>> get col => FirebaseFirestore.instance.collection('customers');

  /// The saved customer with this phone number, or null (new customer).
  static Future<Customer?> findByPhone(String phone) async {
    final key = phoneKey(phone);
    if (key.isEmpty) return null;
    final d = await col.doc(key).get();
    return d.exists ? Customer.fromDoc(d) : null;
  }

  static Stream<List<Customer>> watchAll() => col.orderBy('lastVisitAt', descending: true).limit(2000).snapshots().map(
        (s) => s.docs.map(Customer.fromDoc).toList(),
      );

  static Future<void> rename(String id, String name) =>
      col.doc(id).update({'name': name.trim(), 'updatedAt': FieldValue.serverTimestamp()});

  /// Admin, one time: adds the customers from past till sales that had a phone number.
  /// Returns how many customers were added or updated.
  static Future<int> importFromPastSales() async {
    final sales = await FirebaseFirestore.instance.collection('sales').where('customerPhone', isNotEqualTo: '').get();
    final byKey = <String, Map<String, dynamic>>{};
    for (final doc in sales.docs) {
      final d = doc.data();
      if (d['customerId'] != null) continue; // already counted when it was sold
      final key = phoneKey((d['customerPhone'] as String?) ?? '');
      if (key.isEmpty) continue;
      final at = d['createdAt'] is Timestamp ? (d['createdAt'] as Timestamp).toDate() : DateTime.now();
      final spent = d['method'] == 'reserved'
          ? 0.0
          : ((d['total'] as num?)?.toDouble() ?? 0) - ((d['refundedTotal'] as num?)?.toDouble() ?? 0);
      final c = byKey.putIfAbsent(key, () => {
            'name': '',
            'phone': (d['customerPhone'] as String?) ?? key,
            'visits': 0,
            'totalSpent': 0.0,
            'first': at,
            'last': at,
            'refs': <DocumentReference<Map<String, dynamic>>>[],
          });
      c['visits'] = (c['visits'] as int) + 1;
      c['totalSpent'] = (c['totalSpent'] as double) + spent;
      if (at.isBefore(c['first'] as DateTime)) c['first'] = at;
      if (!at.isBefore(c['last'] as DateTime)) {
        c['last'] = at;
        final n = ((d['customerName'] as String?) ?? '').trim();
        if (n.isNotEmpty) c['name'] = n; // latest name used
      } else if ((c['name'] as String).isEmpty) {
        c['name'] = ((d['customerName'] as String?) ?? '').trim();
      }
      (c['refs'] as List).add(doc.reference);
    }
    var count = 0;
    for (final e in byKey.entries) {
      final ref = col.doc(e.key);
      await FirebaseFirestore.instance.runTransaction((tx) async {
        final existing = await tx.get(ref);
        final old = existing.data() ?? const <String, dynamic>{};
        final first = e.value['first'] as DateTime;
        final last = e.value['last'] as DateTime;
        final oldFirst = old['firstVisitAt'] is Timestamp ? (old['firstVisitAt'] as Timestamp).toDate() : null;
        final oldLast = old['lastVisitAt'] is Timestamp ? (old['lastVisitAt'] as Timestamp).toDate() : null;
        tx.set(ref, {
          'phoneKey': e.key,
          'phone': (old['phone'] as String?) ?? e.value['phone'],
          'name': ((old['name'] as String?) ?? '').isNotEmpty ? old['name'] : e.value['name'],
          'visits': ((old['visits'] as num?)?.toInt() ?? 0) + (e.value['visits'] as int),
          'totalSpent': ((old['totalSpent'] as num?)?.toDouble() ?? 0) + (e.value['totalSpent'] as double),
          'firstVisitAt': Timestamp.fromDate(oldFirst != null && oldFirst.isBefore(first) ? oldFirst : first),
          'lastVisitAt': Timestamp.fromDate(oldLast != null && oldLast.isAfter(last) ? oldLast : last),
          'updatedAt': FieldValue.serverTimestamp(),
        });
        for (final r in e.value['refs'] as List) {
          tx.update(r as DocumentReference<Map<String, dynamic>>, {'customerId': e.key});
        }
      });
      count++;
    }
    return count;
  }
}
