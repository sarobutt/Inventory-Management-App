import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../data.dart';
import '../export.dart';
import '../order_docs.dart';
import '../orders.dart';
import '../widgets.dart';
import 'scanner_screen.dart';

String _two(int n) => n.toString().padLeft(2, '0');
String fmtOrderDate(DateTime? d) =>
    d == null ? '' : '${_two(d.day)}/${_two(d.month)}/${d.year} ${_two(d.hour)}:${_two(d.minute)}';

/// Create, edit and complete a purchase order (admin only).
class OrderFormScreen extends StatefulWidget {
  final PurchaseOrder? order;
  const OrderFormScreen({super.key, this.order});

  @override
  State<OrderFormScreen> createState() => _OrderFormScreenState();
}

class _OrderFormScreenState extends State<OrderFormScreen> {
  final _formKey = GlobalKey<FormState>();
  late final String _id = widget.order?.id ?? Orders.newId();
  late final String _number = widget.order?.number ?? Orders.newNumber();
  late final _customer = TextEditingController(text: widget.order?.customerName ?? '');
  late final _phone = TextEditingController(text: widget.order?.customerPhone ?? '');
  late final _email = TextEditingController(text: widget.order?.customerEmail ?? '');
  late final _ref = TextEditingController(text: widget.order?.customerRef ?? '');
  late final _notes = TextEditingController(text: widget.order?.notes ?? '');
  late final _amount = TextEditingController(
    text: (widget.order?.effectiveAmount ?? 0) == 0 ? '' : widget.order!.effectiveAmount.toStringAsFixed(2),
  );
  late List<OrderLine> _lines = [...?widget.order?.lines];
  late PaymentStatus _payment = widget.order?.payment ?? PaymentStatus.notPaid;
  late DateTime? _dueDate = widget.order?.dueDate;
  late bool _amountEdited = widget.order?.amount != null;
  late InvoiceInfo? _invoice = widget.order?.invoice;
  (Uint8List, String)? _pendingFile;
  bool _removeInvoice = false;
  bool _busy = false;

  bool get _isNew => widget.order == null;
  OrderStatus get _status => widget.order?.status ?? OrderStatus.draft;
  bool get _isDraft => _status == OrderStatus.draft;

  /// Products can be added, removed, replaced or changed on drafts AND completed orders
  /// (a completed order's stock is adjusted by the difference when saved).
  bool get _linesEditable => _status != OrderStatus.cancelled;

  double get _linesTotal => _lines.fold<double>(0, (a, l) => a + l.total);

  @override
  void dispose() {
    for (final c in [_customer, _phone, _email, _ref, _notes, _amount]) {
      c.dispose();
    }
    super.dispose();
  }

  void _linesChanged() {
    if (!_amountEdited) {
      _amount.text = _linesTotal == 0 ? '' : _linesTotal.toStringAsFixed(2);
    }
  }

  PurchaseOrder _current() {
    final typed = parseMoney(_amount.text);
    return PurchaseOrder(
      id: _id,
      number: _number,
      customerName: _customer.text.trim(),
      customerPhone: _phone.text.trim(),
      customerEmail: _email.text.trim(),
      customerRef: _ref.text.trim(),
      notes: _notes.text.trim(),
      lines: _lines,
      // Only store an amount if it differs from the lines total.
      amount: typed == null || (typed - _linesTotal).abs() < 0.005 ? null : typed,
      payment: _payment,
      dueDate: _dueDate,
      status: _status,
      invoice: _invoice,
    );
  }

  /// Payment due date (printed on the delivery note and invoice), with quick choices.
  Widget _dueDateField(BuildContext context) {
    final today = DateTime.now();
    final base = DateTime(today.year, today.month, today.day);
    Future<void> pick() async {
      final picked = await showDatePicker(
        context: context,
        initialDate: _dueDate ?? base.add(const Duration(days: 30)),
        firstDate: DateTime(base.year - 1),
        lastDate: DateTime(base.year + 5),
        helpText: 'Payment due date',
      );
      if (picked != null && mounted) setState(() => _dueDate = picked);
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: pick,
        child: InputDecorator(
          decoration: InputDecoration(
            labelText: 'Payment due date',
            helperText: 'Shown on the delivery note and invoice',
            prefixIcon: const Icon(Icons.event_available_outlined),
            suffixIcon: _dueDate == null
                ? null
                : IconButton(
                    tooltip: 'No due date',
                    icon: const Icon(Icons.clear),
                    onPressed: () => setState(() => _dueDate = null),
                  ),
          ),
          child: Text(_dueDate == null ? 'Not set – tap to choose' : formatDate(_dueDate)),
        ),
      ),
      const SizedBox(height: 6),
      Wrap(spacing: 8, runSpacing: 4, children: [
        for (final (label, days) in const [('On delivery', 0), ('7 days', 7), ('15 days', 15), ('30 days', 30), ('60 days', 60), ('90 days', 90)])
          ActionChip(
            label: Text(label),
            onPressed: () => setState(() => _dueDate = base.add(Duration(days: days))),
          ),
      ]),
    ]);
  }

  // ---------------- Lines ----------------

  Future<void> _addProduct({String? query}) async {
    final line = await showModalBottomSheet<OrderLine>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _SourcePicker(existing: _lines, initialQuery: query),
    );
    if (line == null) return;
    setState(() {
      final i = _lines.indexWhere((l) => l.productId == line.productId);
      if (i >= 0) {
        _lines[i] = _lines[i].copyWith(quantity: _lines[i].quantity + line.quantity, unitPrice: line.unitPrice);
      } else {
        _lines = [..._lines, line];
      }
      _linesChanged();
    });
  }

  Future<void> _scan() async {
    final code = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const ScannerScreen()));
    if (code == null || !mounted) return;
    await _addProduct(query: code);
  }

  Future<void> _editLine(int i) async {
    final l = _lines[i];
    final result = await showLineDialog(context, title: l.productName, quantity: l.quantity, unitPrice: l.unitPrice);
    if (result == null) return;
    setState(() {
      _lines[i] = l.copyWith(quantity: result.$1, unitPrice: result.$2);
      _linesChanged();
    });
  }

  /// "Batch 6464 ×3, 6469 ×2" (completed) or the batch chosen to take first.
  String _batchText(OrderLine l) {
    if (l.taken.isNotEmpty && l.batchPref.isEmpty) {
      return 'Batch ${Batches.combine(l.taken).map((t) => '${t.code.isEmpty ? t.label : t.code} ×${t.qty}').join(', ')}';
    }
    if (l.batchPref.isNotEmpty) return 'Batch ${l.batchPref} first';
    return 'Batch: the one that expires first';
  }

  /// Choose which batch this line takes its stock from (applied when the order is
  /// completed, or when a completed order is saved again).
  Future<void> _pickBatch(int i) async {
    final l = _lines[i];
    List<Batch> batches = const [];
    try {
      final all = await Db.watchProducts(storeId: l.storeId).first;
      batches = all.where((p) => p.id == l.productId).firstOrNull?.batches ?? const [];
    } catch (_) {}
    // A completed order's own units are still "in" its batches for this choice.
    batches = Batches.add(batches, l.taken);
    if (!mounted) return;
    if (batches.isEmpty) {
      showMessage(context, '"${l.productName}" has no batches in ${l.storeName}. Add them in the product.');
      return;
    }
    final picked = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Text('Which batch for this order?', style: Theme.of(ctx).textTheme.titleMedium),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Text('${l.productName} · ${l.quantity} units', maxLines: 2, overflow: TextOverflow.ellipsis),
          ),
          ListTile(
            leading: Icon(l.batchPref.isEmpty ? Icons.radio_button_checked : Icons.radio_button_off),
            title: const Text('Automatic'),
            subtitle: const Text('The batch that expires first'),
            onTap: () => Navigator.pop(ctx, ''),
          ),
          for (final b in batches)
            ListTile(
              leading: Icon(l.batchPref.toUpperCase() == b.code.toUpperCase() && b.code.isNotEmpty
                  ? Icons.radio_button_checked
                  : Icons.radio_button_off),
              title: Text(b.code.isEmpty ? 'No code' : b.code, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(b.expiry == null ? 'No expiry date' : 'Expires ${formatDate(b.expiry)}'),
              trailing: Text('${b.qty} available'),
              enabled: b.code.isNotEmpty,
              onTap: () => Navigator.pop(ctx, b.code),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
            child: Text('If the chosen batch has fewer units, the rest comes from the next batch.',
                style: TextStyle(fontSize: 12.5, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
          ),
        ]),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _lines[i] = _lines[i].withBatchPref(picked);
      _linesChanged();
    });
    if (_status == OrderStatus.completed && mounted) {
      showMessage(context, 'Tap "Save changes" to take the stock from this batch.');
    }
  }

  void _removeLine(int i) => setState(() {
        _lines = [..._lines]..removeAt(i);
        _linesChanged();
      });

  // ---------------- Invoice ----------------

  Future<void> _pickInvoice() async {
    try {
      final file = await FilePicker.pickFile();
      if (file == null) return;
      if (!Orders.isSupportedInvoice(file.name)) {
        if (mounted) showMessage(context, 'Please choose a PDF, JPG or PNG file.');
        return;
      }
      final bytes = await file.readAsBytes();
      if (bytes.length > Orders.maxInvoiceBytes) {
        if (mounted) showMessage(context, 'That file is over 8 MB. Please choose a smaller file.');
        return;
      }
      setState(() {
        _pendingFile = (bytes, file.name);
        _removeInvoice = false;
      });
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _viewInvoice() async {
    final pending = _pendingFile;
    final name = pending?.$2 ?? _invoice?.name ?? 'invoice';
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => InvoiceViewerScreen(
          title: name,
          load: () async => pending?.$1 ?? await Orders.downloadInvoice(_id),
          fileName: name,
        ),
      ),
    );
  }

  Future<void> _applyInvoiceChanges() async {
    if (_removeInvoice && _invoice != null) {
      await Orders.deleteInvoice(_id, unlinkOrder: true);
    }
    final f = _pendingFile;
    if (f != null) await Orders.uploadInvoice(_id, f.$1, f.$2);
  }

  // ---------------- Actions ----------------

  Future<void> _run(Future<void> Function() action, String done) async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _busy = true);
    try {
      await action();
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      messenger.showSnackBar(SnackBar(content: Text(done)));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      if (isAppRefusal(e)) {
        showMessage(context, friendlyError(e));
      } else {
        showError(context, e);
      }
    }
  }

  Future<void> _save() => _run(() async {
        if (_status == OrderStatus.completed) {
          await Orders.saveCompleted(_current()); // adjusts stock for any product changes
        } else {
          await Orders.save(_current(), isNew: _isNew);
        }
        await _applyInvoiceChanges();
      }, _isDraft ? 'Order saved as draft' : 'Order updated – stock adjusted for any product changes');

  Future<void> _complete() async {
    if (!_formKey.currentState!.validate()) return;
    if (_lines.isEmpty) {
      showMessage(context, 'Add at least one product first.');
      return;
    }
    // Summary per store.
    final perStore = <String, (int, int)>{}; // storeName -> (lines, units)
    for (final l in _lines) {
      final v = perStore[l.storeName] ?? (0, 0);
      perStore[l.storeName] = (v.$1 + 1, v.$2 + l.quantity);
    }
    final summary = perStore.entries.map((e) => '• ${e.key}: ${e.value.$2} units (${e.value.$1} products)').join('\n');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Complete order?'),
        content: Text(
          'This will take the stock out of these stores now:\n\n$summary\n\n'
          'Amount: ${money(_current().effectiveAmount)} · ${paymentStatusLabel(_payment)}',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not yet')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Complete & subtract stock')),
        ],
      ),
    );
    if (ok != true) return;
    await _run(() async {
      await Orders.complete(_current());
      await _applyInvoiceChanges();
    }, 'Order completed – stock updated');
  }

  Future<void> _cancelOrder() async {
    final completed = _status == OrderStatus.completed;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cancel this order?'),
        content: Text(completed
            ? 'All ${widget.order!.units} units will be returned to the stores they came from. '
                'This is recorded in the stock audit.'
            : 'The draft will be marked as cancelled.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep order')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(completed ? 'Cancel & return stock' : 'Cancel order'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final missing = await Orders.cancel(widget.order!);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      messenger.showSnackBar(SnackBar(
        content: Text(missing.isEmpty
            ? 'Order cancelled${completed ? ' – stock returned' : ''}'
            : 'Order cancelled. Could not return stock for deleted products: ${missing.join(', ')}'),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      showMessage(context, isAppRefusal(e) ? friendlyError(e) : 'Could not cancel: ${friendlyError(e)}');
    }
  }

  Future<void> _delete() async {
    final ok = await confirmDelete(
      context,
      title: 'Delete order?',
      message: 'Order $_number will be permanently deleted, including its invoice file.',
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      await Orders.delete(widget.order!);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      messenger.showSnackBar(const SnackBar(content: Text('Order deleted')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      showMessage(context, isAppRefusal(e) ? friendlyError(e) : 'Could not delete: ${friendlyError(e)}');
    }
  }

  /// Purchase order or delivery note: print, share, or save as PDF / PNG / Excel.
  Future<void> _documents({OrderDocType? preset}) async {
    final type = preset ??
        await showModalBottomSheet<OrderDocType>(
      context: context,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text('Which document?', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          ),
          ListTile(
            leading: const Icon(Icons.local_shipping_outlined),
            title: const Text('Delivery note'),
            subtitle: const Text('Order prices, batch code, expiry · no storage units'),
            onTap: () => Navigator.pop(ctx, OrderDocType.deliveryNote),
          ),
          ListTile(
            leading: const Icon(Icons.request_quote_outlined),
            title: const Text('Invoice'),
            subtitle: const Text('Same items and prices as the delivery note, with amount due'),
            onTap: () => Navigator.pop(ctx, OrderDocType.invoice),
          ),
          ListTile(
            leading: const Icon(Icons.receipt_long_outlined),
            title: const Text('Purchase order'),
            subtitle: const Text('Retail price only'),
            onTap: () => Navigator.pop(ctx, OrderDocType.purchaseOrder),
          ),
        ]),
      ),
    );
    if (type == null || !mounted) return;

    // Check / change the unit prices first.
    final List<DocLine> details;
    try {
      details = await docLines(_current());
    } catch (e) {
      if (mounted) showError(context, e);
      return;
    }
    if (!mounted) return;
    final edits = await Navigator.push<(List<double?>, List<(String?, DateTime?)>)>(
      context,
      MaterialPageRoute(fullscreenDialog: true, builder: (_) => _DocPricesScreen(type: type, lines: details)),
    );
    if (edits == null || !mounted) return;
    final (prices, docBatches) = edits;
    double? typed(int i) {
      final entered = prices[i];
      final def = defaultDocPrice(type, details[i]);
      if (entered == null) return null;
      if (def != null && (entered - def).abs() < 0.005) return null; // same as the default
      return entered;
    }

    setState(() {
      _lines = [
        for (var i = 0; i < _lines.length; i++)
          () {
            final withPrices = _lines[i].withDocPrices(
              poPrice: type == OrderDocType.purchaseOrder ? typed(i) : _lines[i].poPrice,
              dnPrice: type != OrderDocType.purchaseOrder ? typed(i) : _lines[i].dnPrice, // shared by delivery note & invoice
            );
            // Batch / expiry typed in for the delivery note & invoice (shared by both).
            if (type == OrderDocType.purchaseOrder || i >= docBatches.length) return withPrices;
            final (code, expiry) = docBatches[i];
            return withPrices.withDocBatch(code, expiry);
          }(),
      ];
    });
    if (!_isNew) {
      try {
        if (_isDraft) {
          await Orders.save(_current(), isNew: false);
        } else {
          await Orders.saveDocPrices(_current());
        }
      } catch (e) {
        if (mounted) showError(context, e);
      }
    } else if (mounted) {
      showMessage(context, 'Tap Save to keep these prices and batches with the order.');
    }
    if (!mounted) return;

    final o = _current();
    final date = widget.order?.createdAt;
    final name = orderDocTitle(type);
    await showExportSheet(
      context,
      title: '$name ${o.number}',
      fileBaseName: '${name}_${o.number}',
      pdf: () => buildOrderDocPdf(o, type, date: date),
      xlsx: () => buildOrderDocXlsx(o, type, date: date),
    );
    // After a delivery note, offer the matching invoice straight away.
    if (type == OrderDocType.deliveryNote && mounted) {
      final makeInvoice = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          icon: const Icon(Icons.request_quote_outlined, size: 40),
          title: const Text('Make an invoice too?'),
          content: Text('An invoice for order ${o.number} with the same items and prices as this delivery note.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not now')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Make invoice')),
          ],
        ),
      );
      if (makeInvoice == true && mounted) await _documents(preset: OrderDocType.invoice);
    }
  }

  // ---------------- UI ----------------

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final o = widget.order;
    final hasInvoice = !_removeInvoice && (_pendingFile != null || _invoice != null);

    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: Text(_isNew ? 'New purchase order' : _number),
          actions: [
            IconButton(
              tooltip: 'Delivery note / purchase order',
              icon: const Icon(Icons.description_outlined),
              onPressed: _lines.isEmpty ? null : _documents,
            ),
            if (!_isNew)
              PopupMenuButton<String>(
                onSelected: (v) {
                  if (v == 'cancel') _cancelOrder();
                  if (v == 'delete') _delete();
                },
                itemBuilder: (_) => [
                  if (_status != OrderStatus.cancelled)
                    PopupMenuItem(
                      value: 'cancel',
                      child: ListTile(
                        leading: const Icon(Icons.undo),
                        title: Text(_status == OrderStatus.completed ? 'Cancel & return stock' : 'Cancel order'),
                      ),
                    ),
                  if (_status != OrderStatus.completed)
                    const PopupMenuItem(
                      value: 'delete',
                      child: ListTile(leading: Icon(Icons.delete_outline), title: Text('Delete order')),
                    ),
                ],
              ),
          ],
        ),
        bottomNavigationBar: _status == OrderStatus.cancelled
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: _busy
                      ? const LinearProgressIndicator()
                      : _isDraft
                          ? Row(
                              children: [
                                Expanded(
                                  child: OutlinedButton(
                                    onPressed: _save,
                                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                                    child: const Text('Save draft'),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  flex: 2,
                                  child: FilledButton.icon(
                                    onPressed: _complete,
                                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                                    icon: const Icon(Icons.check_circle_outline),
                                    label: const Text('Complete order'),
                                  ),
                                ),
                              ],
                            )
                          : FilledButton(
                              onPressed: _save,
                              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                              child: const Text('Save changes'),
                            ),
                ),
              ),
        body: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              // ---- Status banner ----
              if (o != null && !_isDraft)
                Container(
                  margin: const EdgeInsets.only(bottom: 16),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: _status == OrderStatus.completed ? Colors.green.withValues(alpha: 0.12) : scheme.errorContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    _status == OrderStatus.completed
                        ? 'Completed by ${o.completedByName} · ${fmtOrderDate(o.completedAt)}\n'
                            'Stock has been taken from the stores. Products can no longer be changed; '
                            'customer, amount, payment and invoice can.'
                        : 'Cancelled by ${o.cancelledByName} · ${fmtOrderDate(o.cancelledAt)}',
                  ),
                ),
              if (o != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text('Created by ${o.createdByName} · ${fmtOrderDate(o.createdAt)}',
                      style: TextStyle(color: scheme.onSurfaceVariant)),
                ),

              // ---- Customer ----
              const SectionTitle('Customer'),
              TextFormField(
                controller: _customer,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(labelText: 'Customer / company name *'),
                validator: (v) => (v ?? '').trim().isEmpty ? 'Customer name is required' : null,
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _phone,
                      keyboardType: TextInputType.phone,
                      decoration: const InputDecoration(labelText: 'Phone'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextFormField(
                      controller: _ref,
                      decoration: const InputDecoration(labelText: 'Their PO / reference'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _email,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(labelText: 'Email'),
              ),

              // ---- Products ----
              SectionTitle('Products (${_lines.length})'),
              if (_lines.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('Add the products the customer wants, and choose which store each one comes from.',
                      style: TextStyle(color: scheme.onSurfaceVariant)),
                ),
              for (var i = 0; i < _lines.length; i++)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    title: Text(_lines[i].productName, style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(
                        'From ${_lines[i].storeName}${_lines[i].sku.isNotEmpty ? ' · SKU ${_lines[i].sku}' : ''}\n'
                        '${_lines[i].quantity} × ${money(_lines[i].unitPrice)} = ${money(_lines[i].total)}',
                      ),
                      InkWell(
                        onTap: _linesEditable ? () => _pickBatch(i) : null,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Row(children: [
                            Icon(Icons.qr_code_2, size: 14, color: scheme.onSurfaceVariant),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(_batchText(_lines[i]),
                                  overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5)),
                            ),
                            if (_linesEditable) ...[
                              const SizedBox(width: 6),
                              Text('change',
                                  style: TextStyle(fontSize: 12.5, color: scheme.primary, fontWeight: FontWeight.w600)),
                            ],
                          ]),
                        ),
                      ),
                    ]),
                    isThreeLine: true,
                    onTap: _linesEditable ? () => _editLine(i) : null,
                    trailing: _linesEditable
                        ? IconButton(
                            tooltip: 'Remove',
                            icon: Icon(Icons.remove_circle_outline, color: scheme.error),
                            onPressed: () => _removeLine(i),
                          )
                        : null,
                  ),
                ),
              if (_status == OrderStatus.completed)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    'You can still add, remove, replace or change products and prices. '
                    'When you tap "Save changes", the stock is adjusted by the difference.',
                    style: TextStyle(color: scheme.onSurfaceVariant),
                  ),
                ),
              if (_linesEditable)
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () => _addProduct(),
                        icon: const Icon(Icons.add),
                        label: const Text('Add product'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton.tonalIcon(
                      onPressed: _scan,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('Scan'),
                    ),
                  ],
                ),
              if (_lines.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    'Products total: ${money(_linesTotal)} · ${_lines.fold<int>(0, (a, l) => a + l.quantity)} units',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),

              // ---- Amount & payment ----
              const SectionTitle('Amount & payment'),
              TextFormField(
                controller: _amount,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: 'Invoice amount',
                  prefixText: '$currencyCode ',
                  helperText: _amountEdited ? 'Entered manually' : 'Calculated from the products',
                  suffixIcon: _amountEdited && _lines.isNotEmpty
                      ? TextButton(
                          onPressed: () => setState(() {
                            _amountEdited = false;
                            _linesChanged();
                          }),
                          child: const Text('Use total'),
                        )
                      : null,
                ),
                onChanged: (_) => setState(() => _amountEdited = true),
                validator: (v) {
                  if ((v ?? '').trim().isEmpty) return null;
                  final a = parseMoney(v!);
                  return a == null || a < 0 ? 'Enter a valid amount' : null;
                },
              ),
              const SizedBox(height: 12),
              SegmentedButton<PaymentStatus>(
                segments: const [
                  ButtonSegment(value: PaymentStatus.notPaid, label: Text('Not paid'), icon: Icon(Icons.close)),
                  ButtonSegment(value: PaymentStatus.pending, label: Text('Pending'), icon: Icon(Icons.schedule)),
                  ButtonSegment(value: PaymentStatus.paid, label: Text('Paid'), icon: Icon(Icons.check)),
                ],
                selected: {_payment},
                onSelectionChanged: (s) => setState(() => _payment = s.first),
              ),
              const SizedBox(height: 12),
              _dueDateField(context),

              // ---- Invoice ----
              const SectionTitle('Invoice'),
              if (hasInvoice)
                Card(
                  child: ListTile(
                    leading: Icon(
                      (_pendingFile?.$2 ?? _invoice?.name ?? '').toLowerCase().endsWith('.pdf')
                          ? Icons.picture_as_pdf_outlined
                          : Icons.image_outlined,
                    ),
                    title: Text(_pendingFile?.$2 ?? _invoice!.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(_pendingFile != null ? 'New file – uploads when you save' : _invoice!.sizeLabel),
                    onTap: _viewInvoice,
                    trailing: PopupMenuButton<String>(
                      onSelected: (v) {
                        if (v == 'view') _viewInvoice();
                        if (v == 'replace') _pickInvoice();
                        if (v == 'remove') {
                          setState(() {
                            _pendingFile = null;
                            _removeInvoice = true;
                          });
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'view', child: Text('View / share')),
                        PopupMenuItem(value: 'replace', child: Text('Replace')),
                        PopupMenuItem(value: 'remove', child: Text('Remove')),
                      ],
                    ),
                  ),
                )
              else
                OutlinedButton.icon(
                  onPressed: _status == OrderStatus.cancelled ? null : _pickInvoice,
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                  icon: const Icon(Icons.upload_file),
                  label: const Text('Upload invoice (PDF, JPG or PNG)'),
                ),

              // ---- Notes ----
              const SectionTitle('Notes'),
              TextFormField(
                controller: _notes,
                minLines: 2,
                maxLines: 5,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(hintText: 'Delivery details, terms, etc.'),
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }
}

/// Quantity + unit price dialog. [maxQuantity] limits the quantity (stock available).
Future<(int, double)?> showLineDialog(
  BuildContext context, {
  required String title,
  required int quantity,
  required double unitPrice,
  int? maxQuantity,
  String? subtitle,
}) {
  final qty = TextEditingController(text: '$quantity');
  final price = TextEditingController(text: unitPrice == 0 ? '' : unitPrice.toStringAsFixed(2));
  final key = GlobalKey<FormState>();
  return showDialog<(int, double)>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Form(
        key: key,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (subtitle != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(subtitle)),
            TextFormField(
              controller: qty,
              autofocus: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                labelText: 'Quantity',
                helperText: maxQuantity == null ? null : 'Up to $maxQuantity available',
              ),
              validator: (v) {
                final n = int.tryParse((v ?? '').trim());
                if (n == null || n < 1) return 'Enter 1 or more';
                if (maxQuantity != null && n > maxQuantity) return 'Only $maxQuantity available';
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: price,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Unit price', prefixText: '$currencyCode '),
              validator: (v) {
                if ((v ?? '').trim().isEmpty) return null;
                final p = parseMoney(v!);
                return p == null || p < 0 ? 'Enter a valid price' : null;
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(
          onPressed: () {
            if (!key.currentState!.validate()) return;
            Navigator.pop(ctx, (int.parse(qty.text.trim()), parseMoney(price.text) ?? 0.0));
          },
          child: const Text('OK'),
        ),
      ],
    ),
  );
}

/// Bottom sheet: find a product, see which stores hold it, pick the store and quantity.
class _SourcePicker extends StatefulWidget {
  final List<OrderLine> existing;
  final String? initialQuery;
  const _SourcePicker({required this.existing, this.initialQuery});

  @override
  State<_SourcePicker> createState() => _SourcePickerState();
}

class _SourcePickerState extends State<_SourcePicker> {
  late final Future<(List<Product>, List<Store>, List<Company>)> _data = () async {
    final results = await Future.wait([
      Db.watchProducts().first,
      Db.watchStores().first,
      Db.watchCompanies().first,
    ]);
    return (results[0] as List<Product>, results[1] as List<Store>, results[2] as List<Company>);
  }();
  late String _q = widget.initialQuery?.trim().toLowerCase() ?? '';
  late final _search = TextEditingController(text: widget.initialQuery ?? '');
  String? _storeFilter;
  String? _groupKey;
  bool _autoOpened = false;

  static String _key(Product p) => p.sku.trim().isNotEmpty ? 'sku:${p.sku.trim().toLowerCase()}' : 'name:${p.name.trim().toLowerCase()}';

  int _alreadyInOrder(String productId) =>
      widget.existing.where((l) => l.productId == productId).fold<int>(0, (a, l) => a + l.quantity);

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _choose(Product p, String storeName) async {
    final available = p.quantity - _alreadyInOrder(p.id);
    final result = await showLineDialog(
      context,
      title: p.name,
      subtitle: 'From $storeName',
      quantity: 1,
      unitPrice: p.prices.wholesale ?? p.prices.retail ?? 0,
      maxQuantity: available,
    );
    if (result == null || !mounted) return;
    Navigator.pop(
      context,
      OrderLine(
        productId: p.id,
        productName: p.name,
        sku: p.sku,
        storeId: p.storeId,
        storeName: storeName,
        companyId: p.companyId,
        quantity: result.$1,
        unitPrice: result.$2,
        retailPrice: p.prices.retail,
        wholesalePrice: p.prices.wholesale,
        batchCode: p.batchCode,
        expiryDate: p.expiryDate,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.85,
        child: FutureBuilder<(List<Product>, List<Store>, List<Company>)>(
          future: _data,
          builder: (context, snap) {
            if (snap.hasError) return ErrorState(snap.error!);
            if (!snap.hasData) return const Loading();
            final (products, stores, companies) = snap.data!;
            final storeById = {for (final s in stores) s.id: s};
            final companyName = {for (final c in companies) c.id: c.name};
            String storeLabel(String id) {
              final s = storeById[id];
              if (s == null) return 'Unknown store';
              final c = companyName[s.companyId];
              return c == null ? s.name : '${s.name} ($c)';
            }

            // Group the same product across stores (by SKU, or by name if no SKU).
            final groups = <String, List<Product>>{};
            for (final p in products) {
              if (_storeFilter != null && p.storeId != _storeFilter) continue;
              if (!productMatches(p.name, p.sku, _q)) continue;
              groups.putIfAbsent(_key(p), () => []).add(p);
            }

            // A scanned barcode that matches exactly one product opens it straight away.
            if (!_autoOpened && widget.initialQuery != null && groups.length == 1) {
              _autoOpened = true;
              _groupKey = groups.keys.first;
            }

            final selected = _groupKey == null ? null : groups[_groupKey];
            if (selected != null) {
              final first = selected.first;
              return ListView(
                children: [
                  ListTile(
                    leading: IconButton(icon: const Icon(Icons.arrow_back), onPressed: () => setState(() => _groupKey = null)),
                    title: Text(first.name, style: Theme.of(context).textTheme.titleMedium),
                    subtitle: Text(first.sku.isEmpty ? 'Choose the store to take it from' : 'SKU ${first.sku} · choose the store'),
                  ),
                  const Divider(height: 1),
                  for (final p in selected)
                    Builder(builder: (context) {
                      final inOrder = _alreadyInOrder(p.id);
                      final available = p.quantity - inOrder;
                      return ListTile(
                        leading: const Icon(Icons.storefront_outlined),
                        title: Text(storeLabel(p.storeId)),
                        subtitle: Text(
                          '${p.quantity} in stock'
                          '${inOrder > 0 ? ' · $inOrder already in this order' : ''}'
                          '${p.prices.wholesale != null ? ' · Wholesale ${money(p.prices.wholesale!)}' : ''}',
                        ),
                        enabled: available > 0,
                        trailing: available > 0
                            ? const Icon(Icons.chevron_right)
                            : Text('None left', style: TextStyle(color: scheme.error)),
                        onTap: available > 0 ? () => _choose(p, storeById[p.storeId]?.name ?? '') : null,
                      );
                    }),
                ],
              );
            }

            final keys = groups.keys.toList()
              ..sort((a, b) => groups[a]!.first.name.toLowerCase().compareTo(groups[b]!.first.name.toLowerCase()));
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: TextField(
                    controller: _search,
                    autofocus: widget.initialQuery == null,
                    decoration: const InputDecoration(hintText: 'Search product name or SKU', prefixIcon: Icon(Icons.search)),
                    onChanged: (v) => setState(() => _q = v.trim().toLowerCase()),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: DropdownButtonFormField<String?>(
                    value: _storeFilter,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Only from store', isDense: true),
                    items: [
                      const DropdownMenuItem<String?>(value: null, child: Text('All stores')),
                      for (final s in stores) DropdownMenuItem<String?>(value: s.id, child: Text(storeLabel(s.id))),
                    ],
                    onChanged: (v) => setState(() => _storeFilter = v),
                  ),
                ),
                Expanded(
                  child: keys.isEmpty
                      ? EmptyState(
                          icon: Icons.search_off,
                          title: 'No products found',
                          hint: widget.initialQuery != null ? 'Barcode ${widget.initialQuery} is not in any store.' : null,
                        )
                      : ListView.builder(
                          itemCount: keys.length,
                          itemBuilder: (_, i) {
                            final g = groups[keys[i]]!;
                            final total = g.fold<int>(0, (a, p) => a + p.quantity);
                            return ListTile(
                              title: Text(g.first.name),
                              subtitle: Text(
                                '${g.first.sku.isNotEmpty ? 'SKU ${g.first.sku} · ' : ''}'
                                'In ${g.length} store${g.length == 1 ? '' : 's'} · $total in stock',
                              ),
                              trailing: const Icon(Icons.chevron_right),
                              onTap: () => setState(() => _groupKey = keys[i]),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Shows an invoice (PDF, or a photo converted to PDF) with share / print buttons.
class InvoiceViewerScreen extends StatelessWidget {
  final String title;
  final String fileName;
  final Future<Uint8List> Function() load;

  const InvoiceViewerScreen({super.key, required this.title, required this.fileName, required this.load});

  Future<Uint8List> _asPdf() async {
    final bytes = await load();
    if (fileName.toLowerCase().endsWith('.pdf')) return bytes;
    final doc = pw.Document();
    final image = pw.MemoryImage(bytes);
    doc.addPage(pw.Page(
      pageFormat: PdfPageFormat.a4,
      build: (_) => pw.Center(child: pw.Image(image, fit: pw.BoxFit.contain)),
    ));
    return doc.save();
  }

  @override
  Widget build(BuildContext context) {
    final pdfName = fileName.toLowerCase().endsWith('.pdf') ? fileName : '$fileName.pdf';
    return Scaffold(
      appBar: AppBar(title: Text(title, overflow: TextOverflow.ellipsis)),
      body: PdfPreview(
        build: (_) => _asPdf(),
        pdfFileName: pdfName,
        canChangeOrientation: false,
        canChangePageFormat: false,
        canDebug: false,
      ),
    );
  }
}


/// Unit prices for a purchase order / delivery note: filled in with the retail (PO) or
/// wholesale (DN) price, or the price typed last time; any of them can be changed.
class _DocPricesScreen extends StatefulWidget {
  final OrderDocType type;
  final List<DocLine> lines;
  const _DocPricesScreen({required this.type, required this.lines});

  @override
  State<_DocPricesScreen> createState() => _DocPricesScreenState();
}

class _DocPricesScreenState extends State<_DocPricesScreen> {
  late final List<TextEditingController> _ctrls = [
    for (final l in widget.lines)
      TextEditingController(text: docUnitPrice(widget.type, l)?.toStringAsFixed(2) ?? ''),
  ];

  // Batch / expiry typed in by hand per line (both null = automatic from the batches).
  late final List<(String?, DateTime?)> _batches = [
    for (final l in widget.lines)
      l.manual ? ((l.parts.isEmpty ? '' : l.parts.first.code), (l.parts.isEmpty ? null : l.parts.first.expiry)) : (null, null),
  ];

  String _batchLabel(int i) {
    final (code, expiry) = _batches[i];
    if (code == null && expiry == null) return widget.lines[i].batchText;
    return BatchTake(code ?? '', expiry, widget.lines[i].quantity).label;
  }

  Future<void> _editBatch(int i) async {
    final l = widget.lines[i];
    final (code0, exp0) = _batches[i];
    final auto = code0 == null && exp0 == null;
    final codeCtrl = TextEditingController(text: auto ? (l.parts.length == 1 ? l.parts.first.code : '') : (code0 ?? ''));
    DateTime? expiry = auto ? (l.parts.length == 1 ? l.parts.first.expiry : null) : exp0;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: Text(l.name, maxLines: 2, overflow: TextOverflow.ellipsis),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Batch and expiry printed on the delivery note and invoice for these ${l.quantity} units.',
                style: TextStyle(fontSize: 13, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
            const SizedBox(height: 12),
            TextField(
              controller: codeCtrl,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9\-/.]'))],
              decoration: const InputDecoration(labelText: 'Batch code'),
            ),
            const SizedBox(height: 12),
            InkWell(
              onTap: () async {
                final now = DateTime.now();
                final picked = await showDatePicker(
                  context: ctx,
                  initialDate: expiry ?? DateTime(now.year + 1, now.month, now.day),
                  firstDate: DateTime(now.year - 5),
                  lastDate: DateTime(now.year + 20),
                  helpText: 'Expiry date',
                );
                if (picked != null) setD(() => expiry = picked);
              },
              child: InputDecorator(
                decoration: InputDecoration(
                  labelText: 'Expiry date',
                  suffixIcon: expiry == null
                      ? null
                      : IconButton(icon: const Icon(Icons.clear), onPressed: () => setD(() => expiry = null)),
                ),
                child: Text(expiry == null ? 'Tap to choose' : formatDate(expiry)),
              ),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, 'auto'), child: const Text('Automatic')),
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, 'save'), child: const Text('Use this')),
          ],
        ),
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      if (result == 'auto' || (codeCtrl.text.trim().isEmpty && expiry == null)) {
        _batches[i] = (null, null);
      } else {
        _batches[i] = (codeCtrl.text.trim().toUpperCase(), expiry);
      }
    });
  }

  @override
  void dispose() {
    for (final c in _ctrls) {
      c.dispose();
    }
    super.dispose();
  }

  double? _value(int i) => parseMoney(_ctrls[i].text);

  bool get _valid {
    for (var i = 0; i < _ctrls.length; i++) {
      final t = _ctrls[i].text.trim();
      if (t.isEmpty) continue;
      final v = _value(i);
      if (v == null || v < 0) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final isPo = widget.type == OrderDocType.purchaseOrder;
    final scheme = Theme.of(context).colorScheme;
    var total = 0.0;
    for (var i = 0; i < widget.lines.length; i++) {
      total += (_value(i) ?? 0) * widget.lines[i].quantity;
    }

    return Scaffold(
      appBar: AppBar(
        title: Text('${orderDocTitle(widget.type)} prices'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton(
              onPressed: _valid
                  ? () => Navigator.pop(context, ([for (var i = 0; i < _ctrls.length; i++) _value(i)], _batches))
                  : null,
              child: const Text('Continue'),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          Text(
            'Unit prices start as the ${isPo ? 'retail' : 'order\'s'} price. Change any of them for this '
            '${isPo ? 'purchase order' : 'delivery note'}; the product’s own prices are not changed.'
            '${isPo ? '' : ' Tap "Batch" on a line to change the batch code or expiry date printed on it.'}',
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          for (var i = 0; i < widget.lines.length; i++)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(widget.lines[i].name, style: const TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(
                    [
                      'Qty ${widget.lines[i].quantity}',
                      if (defaultDocPrice(widget.type, widget.lines[i]) != null)
                        '${isPo ? 'Retail' : 'Order price'} ${money(defaultDocPrice(widget.type, widget.lines[i])!)}',
                    ].join(' · '),
                    style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
                  ),
                  if (!isPo)
                    InkWell(
                      onTap: () => _editBatch(i),
                      child: Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Row(children: [
                          Icon(Icons.qr_code_2, size: 16, color: scheme.onSurfaceVariant),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Batch: ${_batchLabel(i)}'
                              '${_batches[i].$1 != null || _batches[i].$2 != null ? ' (typed in)' : ''}',
                              style: const TextStyle(fontSize: 13),
                            ),
                          ),
                          Text('Edit', style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w600)),
                        ]),
                      ),
                    ),
                  const SizedBox(height: 8),
                  Row(children: [
                    Expanded(
                      child: TextField(
                        controller: _ctrls[i],
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: 'Unit price (QAR)', isDense: true),
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 110,
                      child: Text(
                        money((_value(i) ?? 0) * widget.lines[i].quantity),
                        textAlign: TextAlign.right,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ]),
                ]),
              ),
            ),
          const SizedBox(height: 8),
          Row(children: [
            const Expanded(child: Text('Total', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
            Text(money(total), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          ]),
        ],
      ),
    );
  }
}
