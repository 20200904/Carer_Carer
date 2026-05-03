import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/di/providers.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_surfaces.dart';
import '../../../models/reminder.dart';

/// All active reminders the carer has set during conversations with Kera.
/// Cancelling here both removes the OS-level scheduled notification and
/// soft-deletes the row in Supabase (`is_active = false`) — see
/// [ReminderService.cancel].
class RemindersScreen extends ConsumerWidget {
  const RemindersScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final asyncReminders = ref.watch(activeRemindersProvider);

    return AppPageScaffold(
      title: 'Reminders',
      subtitle: 'Alarms set during your chats with Kera. Tap a reminder to cancel.',
      child: asyncReminders.when(
        loading: () => const Padding(
          padding: EdgeInsets.only(top: 80),
          child: Center(child: CircularProgressIndicator()),
        ),
        error: (e, _) => Padding(
          padding: const EdgeInsets.only(top: 60),
          child: Text(
            "Couldn't load reminders. Pull down to retry.",
            style: TextStyle(color: AppColors.hint(context)),
          ),
        ),
        data: (reminders) {
          if (reminders.isEmpty) {
            return const _EmptyState();
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final r in reminders) ...[
                _ReminderTile(reminder: r),
                const SizedBox(height: 12),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _ReminderTile extends ConsumerWidget {
  final Reminder reminder;

  const _ReminderTile({required this.reminder});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return GlassPanel(
      onTap: () => _confirmCancel(context, ref),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppColors.glassBorder(context)),
              color: AppColors.glassSecondaryFill(context),
            ),
            child: Icon(
              _iconFor(reminder.kind),
              color: AppColors.secondary,
              size: 24,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  reminder.label,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppColors.label(context),
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                Text(
                  _whenLine(reminder),
                  style: TextStyle(
                    fontSize: 13,
                    color: AppColors.hint(context),
                  ),
                ),
              ],
            ),
          ),
          Icon(Icons.close_rounded, color: AppColors.muted(context), size: 20),
        ],
      ),
    );
  }

  Future<void> _confirmCancel(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cancel this reminder?'),
        content: Text(
          '${reminder.label}\n${_whenLine(reminder)}',
          style: const TextStyle(height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep it'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Cancel reminder'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(reminderServiceProvider).cancel(reminder);
    ref.invalidate(activeRemindersProvider);
  }

  String _whenLine(Reminder r) {
    final timeStr =
        '${r.hour.toString().padLeft(2, '0')}:${r.minute.toString().padLeft(2, '0')}';
    final cadence = switch (r.recurrence) {
      ReminderRecurrence.once =>
        r.date != null ? _humanDate(r.date!) : 'once',
      ReminderRecurrence.daily => 'every day',
      ReminderRecurrence.weekdays => 'weekdays',
      ReminderRecurrence.weekends => 'weekends',
      ReminderRecurrence.weekly => 'weekly',
    };
    return '$timeStr · $cadence';
  }

  static String _humanDate(DateTime d) {
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${days[d.weekday - 1]} ${d.day} ${months[d.month - 1]}';
  }

  IconData _iconFor(ReminderKind kind) => switch (kind) {
        ReminderKind.medication => Icons.medication_outlined,
        ReminderKind.appointment => Icons.event_outlined,
        ReminderKind.task => Icons.check_circle_outline,
        ReminderKind.selfCare => Icons.spa_outlined,
        ReminderKind.other => Icons.alarm_rounded,
      };
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 60),
      child: Center(
        child: Column(
          children: [
            Icon(
              Icons.alarm_off_rounded,
              size: 48,
              color: AppColors.muted(context),
            ),
            const SizedBox(height: 16),
            Text(
              'No reminders set yet',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: AppColors.label(context),
              ),
            ),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text(
                "When you ask Kera to remind you about something during a chat, "
                "she'll offer to set an alarm. You'll always confirm before "
                "anything is scheduled.",
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14,
                  height: 1.45,
                  color: AppColors.hint(context),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
