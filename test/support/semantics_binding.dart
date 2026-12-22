import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

// Mirror the native tree across incremental updates. A parent need not be sent
// again when just its child's value changes; removed nodes need no update.
class SemanticsTreeBinding extends AutomatedTestWidgetsFlutterBinding {
  final children = <int, List<int>>{};
  final orphans = <String>[];
  String stage = 'application';
  int batches = 0;

  @override
  ui.SemanticsUpdateBuilder createSemanticsUpdateBuilder() => _BuilderSpy(this);

  void accept(Map<int, ({List<int> children, String label})> updates) {
    batches++;
    for (final entry in updates.entries) {
      children[entry.key] = entry.value.children;
    }
    final reachable = <int>{};
    void visit(int id) {
      if (!reachable.add(id)) return;
      for (final child in children[id] ?? <int>[]) {
        visit(child);
      }
    }

    visit(0);
    for (final entry in updates.entries) {
      if (!reachable.contains(entry.key)) {
        orphans.add('$stage: node ${entry.key} "${entry.value.label}"');
      }
    }
    // Native serialization drops detached subtrees. Do not retain their old
    // edges or report nodes omitted from a later batch as new orphans.
    children.removeWhere((id, _) => !reachable.contains(id));
  }
}

class _BuilderSpy extends Fake implements ui.SemanticsUpdateBuilder {
  _BuilderSpy(this.binding);
  final SemanticsTreeBinding binding;
  final delegate = ui.SemanticsUpdateBuilder();
  final updates = <int, ({List<int> children, String label})>{};

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #updateNode) {
      final values = invocation.namedArguments;
      updates[values[#id] as int] = (
        children: List<int>.from(values[#childrenInTraversalOrder] as Iterable),
        label: values[#label] as String,
      );
      return null;
    }
    return super.noSuchMethod(invocation);
  }

  @override
  void updateCustomAction({
    required int id,
    String? label,
    String? hint,
    int overrideId = -1,
  }) => delegate.updateCustomAction(
    id: id,
    label: label,
    hint: hint,
    overrideId: overrideId,
  );

  @override
  ui.SemanticsUpdate build() {
    binding.accept(updates);
    return delegate.build();
  }
}
