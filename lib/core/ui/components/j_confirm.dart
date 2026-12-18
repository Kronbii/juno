import 'package:flutter/material.dart';

/// Asks before something that can't be taken back. True when confirmed.
/// [what] names the thing ("this budget"); [detail] says what follows.
Future<bool> confirmDelete(BuildContext context, {required String what, String? detail}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Delete $what?'),
      content: detail == null ? null : Text(detail),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Keep')),
        TextButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Delete')),
      ],
    ),
  );
  return ok ?? false;
}
