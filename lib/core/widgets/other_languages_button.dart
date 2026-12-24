import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/providers.dart';
import '../../domain/models/models.dart';
import 'focus_highlight.dart';

/// "Show 9 categories in other languages", at the end of the Movies and Series
/// tabs. Not there when nothing is folded away.
class OtherLanguagesButton extends ConsumerWidget {
  const OtherLanguagesButton({super.key, required this.type});

  final CategoryType type;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(otherLanguageCountProvider(type)).value ?? 0;
    if (count == 0) return const SizedBox.shrink();
    final shown = ref.watch(showOtherLanguagesProvider(type));
    final categories = count == 1 ? '1 category' : '$count categories';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
      child: Align(
        alignment: Alignment.centerLeft,
        child: FocusHighlight(
          borderRadius: 20,
          ensureVisible: true,
          child: OutlinedButton.icon(
            onPressed:
                ref.read(showOtherLanguagesProvider(type).notifier).toggle,
            icon: Icon(shown ? Icons.expand_less : Icons.translate, size: 18),
            label: Text(shown
                ? 'Hide other languages'
                : 'Show $categories in other languages'),
          ),
        ),
      ),
    );
  }
}
