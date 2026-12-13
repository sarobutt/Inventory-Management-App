import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../auth.dart';
import '../barcode.dart';
import '../data.dart';
import '../report.dart';
import '../widgets.dart';
import 'audit_screen.dart';
import 'move_products_screen.dart';
import 'scanner_screen.dart';

/// Create a product in a store (product == null) or edit/delete an existing one.
class ProductFormScreen extends StatefulWidget {
  final String companyId;
  final String storeId;
  final Product? product;

  /// Pre-filled barcode (e.g. from scanning on the store page); its details are looked up automatically.
  final String? initialSku;
  const ProductFormScreen({
    super.key,
    required this.companyId,
    required this.storeId,
    this.product,
    this.initialSku,
  });

  @override
  State<ProductFormScreen> createState() => _ProductFormScreenState();
}

class _ProductFormScreenState extends State<ProductFormScreen> {
  final _formKey = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.product?.name ?? '');
  late final _sku = TextEditingController(text: widget.product?.sku ?? '');
  late final _retail = TextEditingController(text: _fmt(widget.product?.prices.retail));
  late final _wholesale = TextEditingController(text: _fmt(widget.product?.prices.wholesale));
  late final _cost = TextEditingController(text: _fmt(widget.product?.prices.cost));

  static String _fmt(double? v) => v == null ? '' : v.toStringAsFixed(2);
  late final _quantity = TextEditingController(text: '${widget.product?.quantity ?? 0}');
  late final _reorder = TextEditingController(text: widget.product?.reorderLevel?.toString() ?? '');
  late final _description = TextEditingController(text: widget.product?.description ?? '');
  late final _batch = TextEditingController(text: widget.product?.batchCode ?? '');
  late DateTime? _expiry = widget.product?.expiryDate;
  bool _saving = false;

  // Product photo: the saved one, a newly taken/chosen one, or marked for removal.
  Uint8List? _photo;
  Uint8List? _newPhoto;
  bool _removePhoto = false;

  // Barcode lookup state
  bool _lookingUp = false;
  String? _lookupNote;
  bool _lookupFound = false;
  String? _suggestedName; // found name when the name field was already filled

  bool get _isEdit => widget.product != null;

  @override
  void initState() {
    super.initState();
    final existing = widget.product;
    if (existing != null && existing.hasImage) {
      Db.productImage(existing).then((bytes) {
        if (mounted && bytes != null) setState(() => _photo = bytes);
      });
    }
    final sku = widget.initialSku;
    if (sku != null && sku.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _applyCode(sku);
      });
    }
  }

  /// Opens the camera, puts the barcode into SKU and fills in the product details.
  Future<void> _scan() async {
    final code = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const ScannerScreen()),
    );
    if (code == null || !mounted) return;
    await _applyCode(code);
  }

  Future<void> _applyCode(String code) async {

    setState(() {
      _sku.text = code;
      _lookingUp = true;
      _lookupNote = null;
      _suggestedName = null;
    });

    final info = await lookupBarcode(code, preferStoreId: widget.storeId);
    if (!mounted) return;
    setState(() => _lookingUp = false);

    // Already in this store? Don't allow a duplicate: offer to open the existing product.
    final existing = info.existing;
    if (existing != null && existing.storeId == widget.storeId && existing.id != widget.product?.id) {
      await _promptExisting(existing);
      if (mounted) {
        setState(() {
          _sku.text = widget.product?.sku ?? '';
          _lookupNote = null;
        });
      }
      return;
    }

    setState(() {
      _lookupFound = info.found;
      if (!info.found) {
        _lookupNote = 'Barcode $code not found in any database. Please type the product name.';
        return;
      }
      if (_name.text.trim().isEmpty) {
        _name.text = info.name!;
      } else if (_name.text.trim() != info.name) {
        _suggestedName = info.name;
      }
      final found = info.prices;
      if (found != null) {
        if (_retail.text.trim().isEmpty && found.retail != null) _retail.text = _fmt(found.retail);
        if (_wholesale.text.trim().isEmpty && found.wholesale != null) _wholesale.text = _fmt(found.wholesale);
        if (_cost.text.trim().isEmpty && found.cost != null) _cost.text = _fmt(found.cost);
      }
      if (_description.text.trim().isEmpty && info.description != null) _description.text = info.description!;
      _lookupNote = 'Found in ${info.source}: ${info.name}';
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _sku.dispose();
    _retail.dispose();
    _wholesale.dispose();
    _cost.dispose();
    _quantity.dispose();
    _reorder.dispose();
    _description.dispose();
    _batch.dispose();
    super.dispose();
  }

  double? _parsePrice(String text) => parseMoney(text);

  void _step(int delta) {
    final current = int.tryParse(_quantity.text.trim()) ?? 0;
    final next = current + delta < 0 ? 0 : current + delta;
    setState(() => _quantity.text = '$next');
  }

  /// "Product already exists" prompt. Returns true if the user opened the existing product.
  Future<bool> _promptExisting(Product existing) async {
    final open = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.inventory_2_outlined),
        title: const Text('Product already exists'),
        content: Text(
          '“${existing.name}” already has barcode/SKU ${existing.sku} in this store '
          '(stock: ${existing.quantity}).\n\nEach barcode can only be added once per store.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Open existing product')),
        ],
      ),
    );
    if (open == true && mounted) {
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => ProductFormScreen(companyId: widget.companyId, storeId: widget.storeId, product: existing),
          fullscreenDialog: true,
        ),
      );
      return true;
    }
    return false;
  }

  Future<void> _pickExpiry() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _expiry ?? DateTime(now.year + 1, now.month, now.day),
      firstDate: DateTime(now.year - 5),
      lastDate: DateTime(now.year + 20),
      helpText: 'Expiry date',
    );
    if (picked != null && mounted) setState(() => _expiry = picked);
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);
    try {
      final name = _name.text.trim();
      final sku = _sku.text.trim();

      // Block duplicate SKUs within this store.
      if (sku.isNotEmpty) {
        final existing = await Db.findInStoreBySku(widget.storeId, sku);
        if (existing != null && existing.id != widget.product?.id) {
          if (!mounted) return;
          setState(() => _saving = false);
          await _promptExisting(existing);
          return;
        }
      }

      final prices = Prices(
        retail: _parsePrice(_retail.text),
        wholesale: _parsePrice(_wholesale.text),
        cost: _parsePrice(_cost.text),
      );
      final quantity = int.tryParse(_quantity.text.trim()) ?? 0;
      final reorderText = _reorder.text.trim();
      final reorderLevel = reorderText.isEmpty ? null : int.tryParse(reorderText);
      final description = _description.text.trim();
      final String productId;
      var synced = 0;
      if (_isEdit) {
        productId = widget.product!.id;
        synced = await Db.updateProduct(
          widget.product!.id,
          companyId: widget.companyId,
          storeId: widget.storeId,
          name: name,
          sku: sku,
          prices: prices,
          quantity: quantity,
          previousQuantity: widget.product!.quantity,
          reorderLevel: reorderLevel,
          description: description,
          batchCode: _batch.text.trim(),
          expiryDate: _expiry,
        );
      } else {
        productId = await Db.createProduct(
          companyId: widget.companyId,
          storeId: widget.storeId,
          name: name,
          sku: sku,
          prices: prices,
          quantity: quantity,
          reorderLevel: reorderLevel,
          description: description,
          batchCode: _batch.text.trim(),
          expiryDate: _expiry,
        );
      }
      if (_newPhoto != null) {
        await Db.setProductImage(productId, _newPhoto!);
      } else if (_removePhoto && (widget.product?.hasImage ?? false)) {
        // The photo may belong to the same product in another storage unit: remove it there.
        await Db.removeProductImage(widget.product!.imageId);
      }
      if (mounted) {
        Navigator.pop(context);
        showMessage(
          context,
          !_isEdit
              ? 'Product added'
              : (synced > 0
                  ? 'Product updated – also in $synced other storage unit${synced == 1 ? '' : 's'}'
                  : 'Product updated'),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        showError(context, e);
      }
    }
  }

  /// Export just this product (all its details, with its photo).
  Future<void> _exportProduct() async {
    final p = widget.product;
    if (p == null) return;
    try {
      final company = await Db.watchCompany(p.companyId).first;
      final store = await Db.watchStore(p.storeId).first;
      if (!mounted) return;
      await exportProducts(
        context,
        scope: p.name,
        products: [p],
        companies: [if (company != null) company],
        stores: [if (store != null) store],
        isAdmin: Session.isAdmin(context),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _pickPhoto(ImageSource source) async {
    try {
      final picked = await ImagePicker().pickImage(
        source: source,
        maxWidth: 800,
        maxHeight: 800,
        imageQuality: 70, // small JPEG (~50–100 KB) so it fits the free database
      );
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      if (bytes.length > 900 * 1024) throw StateError('Photo is too large – please choose a smaller one.');
      if (mounted) {
        setState(() {
          _newPhoto = bytes;
          _removePhoto = false;
        });
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Widget _photoField() {
    final scheme = Theme.of(context).colorScheme;
    final shown = _newPhoto ?? (_removePhoto ? null : _photo);
    final hadPhoto = widget.product?.hasImage ?? false;
    return Column(children: [
      Center(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Container(
            width: 160,
            height: 160,
            color: scheme.surfaceContainerHighest,
            child: shown != null
                ? Image.memory(shown, fit: BoxFit.cover, gaplessPlayback: true)
                : (hadPhoto && !_removePhoto && _photo == null
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(Icons.add_a_photo_outlined, size: 48, color: scheme.onSurfaceVariant)),
          ),
        ),
      ),
      const SizedBox(height: 8),
      Wrap(alignment: WrapAlignment.center, spacing: 8, children: [
        TextButton.icon(
          onPressed: _saving ? null : () => _pickPhoto(ImageSource.camera),
          icon: const Icon(Icons.photo_camera_outlined),
          label: const Text('Take photo'),
        ),
        TextButton.icon(
          onPressed: _saving ? null : () => _pickPhoto(ImageSource.gallery),
          icon: const Icon(Icons.photo_library_outlined),
          label: const Text('Gallery'),
        ),
        if (shown != null)
          TextButton.icon(
            onPressed: _saving
                ? null
                : () => setState(() {
                      _newPhoto = null;
                      _removePhoto = true;
                    }),
            icon: const Icon(Icons.delete_outline),
            label: const Text('Remove'),
          ),
      ]),
      const SizedBox(height: 12),
    ]);
  }

  Future<void> _moveProduct() async {
    try {
      final result = await runMoveFlow(context, [widget.product!], fromStoreId: widget.storeId);
      if (result == null || !mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      messenger.showSnackBar(SnackBar(content: Text('Done: ${result.summary}')));
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _delete() async {
    final ok = await confirmDelete(
      context,
      title: 'Delete product?',
      message: '“${widget.product!.name}” will be permanently deleted.',
    );
    if (!ok) return;
    try {
      await Db.deleteProduct(widget.product!);
      if (mounted) {
        Navigator.pop(context);
        showMessage(context, 'Product deleted');
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Widget _priceField(TextEditingController controller, String label) => TextFormField(
        controller: controller,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(labelText: label, hintText: 'Optional', prefixText: '$currencyCode '),
        validator: (v) {
          if (v == null || v.trim().isEmpty) return null;
          final p = _parsePrice(v);
          if (p == null || p < 0) return 'Invalid price';
          return null;
        },
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_isEdit ? 'Edit product' : 'New product'),
        actions: [
          if (_isEdit)
            IconButton(
              tooltip: 'Export this product (Excel, PDF, PNG)',
              icon: const Icon(Icons.ios_share),
              onPressed: _saving ? null : _exportProduct,
            ),
          if (_isEdit)
            IconButton(
              tooltip: 'Move to another store',
              icon: const Icon(Icons.drive_file_move_outline),
              onPressed: _saving ? null : _moveProduct,
            ),
          if (_isEdit)
            IconButton(
              tooltip: 'Stock history',
              icon: const Icon(Icons.history),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => AuditScreen(
                    companyId: widget.companyId,
                    storeId: widget.storeId,
                    productId: widget.product!.id,
                    productName: widget.product!.name,
                  ),
                ),
              ),
            ),
          if (_isEdit)
            IconButton(tooltip: 'Delete product', icon: const Icon(Icons.delete_outline), onPressed: _delete),
        ],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _photoField(),
            FilledButton.tonalIcon(
              onPressed: _lookingUp || _saving ? null : _scan,
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Scan barcode'),
            ),
            if (_lookingUp)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Row(
                  children: [
                    SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                    SizedBox(width: 10),
                    Text('Looking up product…'),
                  ],
                ),
              )
            else if (_lookupNote != null)
              _LookupNote(
                text: _lookupNote!,
                found: _lookupFound,
                suggestedName: _suggestedName,
                onUseName: () => setState(() {
                  _name.text = _suggestedName!;
                  _suggestedName = null;
                }),
              ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _name,
              autofocus: !_isEdit,
              maxLength: 200,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(labelText: 'Product name *', hintText: 'e.g. Widget Pro'),
              validator: (v) => (v == null || v.trim().isEmpty) ? 'Product name is required' : null,
            ),
            const SizedBox(height: 8),
            TextFormField(
              controller: _sku,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(
                labelText: 'SKU / barcode',
                hintText: 'Optional',
                suffixIcon: IconButton(
                  tooltip: 'Scan barcode',
                  icon: const Icon(Icons.qr_code_scanner),
                  onPressed: _lookingUp || _saving ? null : _scan,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                const Icon(Icons.lock_outline, size: 16),
                const SizedBox(width: 6),
                Text('Prices (only admins can change these)', style: Theme.of(context).textTheme.labelLarge),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Staff can see the Retail price only. Cost and Wholesale are visible to admins only.',
              style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: _priceField(_cost, 'Cost price')),
                const SizedBox(width: 12),
                Expanded(child: _priceField(_wholesale, 'Wholesale price')),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: _priceField(_retail, 'Retail price')),
                const SizedBox(width: 12),
                Expanded(
                  child: TextFormField(
                    controller: _quantity,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    textAlign: TextAlign.center,
                    decoration: InputDecoration(
                      labelText: 'Quantity',
                      prefixIcon: IconButton(icon: const Icon(Icons.remove), onPressed: () => _step(-1)),
                      suffixIcon: IconButton(icon: const Icon(Icons.add), onPressed: () => _step(1)),
                    ),
                    validator: (v) => int.tryParse((v ?? '').trim()) == null ? 'Enter a number' : null,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _reorder,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              enabled: !AppSettings.reorderForAll,
              decoration: InputDecoration(
                labelText: 'Reorder level (optional)',
                hintText: 'Shop setting: ${AppSettings.reorderLevel}',
                helperText: AppSettings.reorderForAll
                    ? 'Set for all products in Profile → Shop settings (${AppSettings.reorderLevel})'
                    : 'Leave empty to use the shop setting (${AppSettings.reorderLevel})',
                prefixIcon: const Icon(Icons.notification_important_outlined),
              ),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _batch,
              textCapitalization: TextCapitalization.characters,
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9\-/.]'))],
              decoration: const InputDecoration(
                labelText: 'Batch code',
                hintText: 'Optional, e.g. B2311A',
                helperText: 'For the stock in this storage unit only',
                prefixIcon: Icon(Icons.qr_code_2),
              ),
              validator: (v) {
                final t = (v ?? '').trim();
                if (t.isEmpty) return null;
                return batchCodePattern.hasMatch(t) ? null : 'Use letters and numbers only';
              },
            ),
            const SizedBox(height: 16),
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: _pickExpiry,
              child: InputDecorator(
                decoration: InputDecoration(
                  labelText: 'Expiry date',
                  prefixIcon: const Icon(Icons.event_outlined),
                  suffixIcon: _expiry == null
                      ? null
                      : IconButton(
                          tooltip: 'Remove expiry date',
                          icon: const Icon(Icons.clear),
                          onPressed: () => setState(() => _expiry = null),
                        ),
                ),
                child: Text(
                  _expiry == null ? 'Optional – tap to choose' : formatDate(_expiry),
                  style: _expiry == null ? TextStyle(color: Theme.of(context).hintColor) : null,
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _description,
              minLines: 3,
              maxLines: 6,
              textCapitalization: TextCapitalization.sentences,
              decoration:
                  const InputDecoration(labelText: 'Description', hintText: 'Optional', alignLabelWithHint: true),
            ),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: _saving ? null : _save,
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
              child: _saving
                  ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                  : Text(_isEdit ? 'Save changes' : 'Add product'),
            ),
            if (_isEdit) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _delete,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(50),
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                icon: const Icon(Icons.delete_outline),
                label: const Text('Delete product'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _LookupNote extends StatelessWidget {
  final String text;
  final bool found;
  final String? suggestedName;
  final VoidCallback onUseName;

  const _LookupNote({required this.text, required this.found, required this.suggestedName, required this.onUseName});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: found ? scheme.primaryContainer : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(found ? Icons.check_circle_outline : Icons.info_outline, size: 20),
              const SizedBox(width: 8),
              Expanded(child: Text(text)),
            ],
          ),
          if (suggestedName != null)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(onPressed: onUseName, child: const Text('Use this name')),
            ),
        ],
      ),
    );
  }
}
