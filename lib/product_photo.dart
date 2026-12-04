import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'data.dart';

/// Small square product photo (loaded lazily, cached on the phone). Shows nothing
/// special when the product has no photo, so lists stay tidy.
class ProductThumb extends StatefulWidget {
  final Product product;
  final double size;
  const ProductThumb(this.product, {super.key, this.size = 48});

  @override
  State<ProductThumb> createState() => _ProductThumbState();
}

class _ProductThumbState extends State<ProductThumb> {
  Future<Uint8List?>? _future;
  String _key = '';

  void _load() {
    final p = widget.product;
    final key = '${p.imageId}@${p.imageV}';
    if (key == _key) return;
    _key = key;
    _future = p.hasImage ? Db.productImage(p) : null;
  }

  @override
  Widget build(BuildContext context) {
    _load();
    final scheme = Theme.of(context).colorScheme;
    final placeholder = Icon(Icons.inventory_2_outlined, color: scheme.onSurfaceVariant, size: widget.size * 0.5);
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: widget.size,
        height: widget.size,
        color: scheme.surfaceContainerHighest,
        alignment: Alignment.center,
        child: _future == null
            ? placeholder
            : FutureBuilder<Uint8List?>(
                future: _future,
                builder: (context, snap) {
                  final bytes = snap.data;
                  if (bytes == null) return placeholder;
                  return Image.memory(
                    bytes,
                    width: widget.size,
                    height: widget.size,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    cacheWidth: (widget.size * 3).round(),
                  );
                },
              ),
      ),
    );
  }
}
