import 'package:flutter/material.dart';

import '../../../core/theme/app_colors.dart';

/// First-run consent prompt for Kera's "remember the week" feature.
///
/// This dialog is the GDPR consent moment for the recent-context snippet.
/// It must give the carer enough to make an informed choice in plain
/// language — what is read, what isn't, and that they can change it.
///
/// Returns:
///   `true`  → carer opted in
///   `false` → carer opted out
///   `null`  → dialog dismissed without a choice (treat as "ask again later")
Future<bool?> showPersonalMemoryConsentDialog(BuildContext context) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => const _PersonalMemoryConsentDialog(),
  );
}

class _PersonalMemoryConsentDialog extends StatelessWidget {
  const _PersonalMemoryConsentDialog();

  @override
  Widget build(BuildContext context) {
    final labelColor = AppColors.label(context);
    final hintColor = AppColors.hint(context);

    return AlertDialog(
      title: Text(
        'Should Kera remember your week?',
        style: TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.4,
          color: labelColor,
        ),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Kera can refer to the last 7 days when she talks to you — '
            'whether you slept badly earlier in the week, what\'s on the '
            'calendar today, that sort of thing. It helps her sound like '
            'someone who knows you, not a stranger.',
            style: TextStyle(fontSize: 14.5, height: 1.4, color: labelColor),
          ),
          const SizedBox(height: 14),
          _BulletLine(text: 'Only the last 7 days. Older days are not used.'),
          _BulletLine(
              text: 'No exact scores, no medication names, no addresses.'),
          _BulletLine(
              text: 'Nothing new is stored — built fresh each conversation.'),
          _BulletLine(
              text: 'You can change your mind anytime in Profile → Memory.'),
          const SizedBox(height: 6),
          Text(
            'If you turn this off, Kera will still talk to you and track your '
            'check-ins — she just won\'t reference earlier days during a chat.',
            style: TextStyle(fontSize: 13, height: 1.4, color: hintColor),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Not for now'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Yes, remember'),
        ),
      ],
    );
  }
}

class _BulletLine extends StatelessWidget {
  final String text;
  const _BulletLine({required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 7, right: 9),
            child: Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: AppColors.label(context).withValues(alpha: 0.7),
                shape: BoxShape.circle,
              ),
            ),
          ),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 13.5,
                height: 1.4,
                color: AppColors.label(context),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
