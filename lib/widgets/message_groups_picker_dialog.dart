import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../data/models/catalog/catalog_product_model.dart';
import '../utils/app_theme.dart';

/// Picker for a composed product's `message_groups` (text options such as
/// Cuisson). Returns the chosen options as `item_messages` rows, or null when
/// cancelled.
class MessageGroupsPickerDialog extends StatefulWidget {
  const MessageGroupsPickerDialog({super.key, required this.product});

  final CatalogProductModel product;

  static Future<List<Map<String, dynamic>>?> show(
    CatalogProductModel product,
  ) {
    return Get.dialog<List<Map<String, dynamic>>>(
      MessageGroupsPickerDialog(product: product),
      barrierDismissible: false,
    );
  }

  @override
  State<MessageGroupsPickerDialog> createState() =>
      _MessageGroupsPickerDialogState();
}

class _MessageGroupsPickerDialogState extends State<MessageGroupsPickerDialog> {
  // group id -> selected option ids (in tap order).
  final Map<int, List<int>> _selected = {};

  int _count(ProductMessageGroupModel g) => _selected[g.id]?.length ?? 0;

  int _max(ProductMessageGroupModel g) => g.maxSelections < 1 ? 1 : g.maxSelections;

  bool get _isValid => widget.product.messageGroups
      .every((g) => _count(g) >= g.requiredCount);

  void _toggle(ProductMessageGroupModel g, ProductMessageOptionModel o) {
    final list = _selected.putIfAbsent(g.id, () => []);
    setState(() {
      if (list.contains(o.id)) {
        list.remove(o.id);
      } else if (_max(g) == 1) {
        list
          ..clear()
          ..add(o.id);
      } else if (list.length < _max(g)) {
        list.add(o.id);
      }
    });
  }

  void _confirm() {
    final rows = <Map<String, dynamic>>[];
    for (final g in widget.product.messageGroups) {
      for (final id in _selected[g.id] ?? const <int>[]) {
        final option = g.options.firstWhere((o) => o.id == id);
        rows.add({
          'message_group_id': g.id,
          'selected_option_id': option.id,
          'option_text': option.text,
          'message_group_name': g.name,
        });
      }
    }
    Get.back(result: rows);
  }

  @override
  Widget build(BuildContext context) {
    final groups = widget.product.messageGroups;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: Get.height * 0.8),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.product.name,
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 12),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final g in groups) ...[
                        Row(
                          children: [
                            Expanded(
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(
                                      text: g.name,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize: 16,
                                      ),
                                    ),
                                    TextSpan(
                                      text: '  (${g.isRequired ? 'Obligatoire' : 'Optionnel'}'
                                          ', Choisissez ${_max(g)})',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: AppTheme.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            Text(
                              '${_count(g)}/${_max(g)}',
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: _count(g) >= g.requiredCount
                                    ? Colors.green.shade700
                                    : Colors.orange.shade800,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final o in g.options)
                              ChoiceChip(
                                label: Text(o.text),
                                selected:
                                    _selected[g.id]?.contains(o.id) ?? false,
                                onSelected: (_) => _toggle(g, o),
                              ),
                          ],
                        ),
                        const SizedBox(height: 16),
                      ],
                    ],
                  ),
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Get.back<List<Map<String, dynamic>>>(),
                    child: const Text('Annuler'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _isValid ? _confirm : null,
                    child: const Text('Confirmer'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
