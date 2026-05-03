import 'package:flutter/material.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_surfaces.dart';
import '../../../models/reminder.dart';
import '../../../services/alarm_intent_extractor.dart';

/// Confirmation card that appears under the orb when Kera detects the carer
/// has asked for a reminder. The carer must tap "Set this reminder" before
/// anything is scheduled — this is the single deliberate confirmation step.
///
/// Design rules:
///  - The full intent (label · time · cadence) is visible without scrolling,
///    so the carer sees exactly what would be created.
///  - "Not now" is the safe default, sized equal to "Set this reminder" so
///    one isn't a tap-trap for the other.
///  - Copy makes the safety boundary explicit: "Kera never sets a reminder
///    on her own — only when you tap to confirm."
class ReminderConfirmationCard extends StatelessWidget {
  final AlarmIntent intent;
  final VoidCallback onConfirm;
  final VoidCallback onDismiss;

  const ReminderConfirmationCard({
    super.key,
    required this.intent,
    required this.onConfirm,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final labelColor = AppColors.label(context);
    final hintColor = AppColors.hint(context);

    return GlassPanel(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                _iconFor(intent.kind),
                size: 20,
                color: AppColors.secondary,
              ),
              const SizedBox(width: 8),
              Text(
                'Set this reminder?',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: labelColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            intent.label,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w500,
              color: labelColor,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            _whenLine(intent),
            style: TextStyle(
              fontSize: 14,
              color: hintColor,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            "Kera never sets a reminder on her own — only when you tap to confirm.",
            style: TextStyle(
              fontSize: 12,
              color: hintColor,
              height: 1.4,
              fontStyle: FontStyle.italic,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _CardButton(
                  label: 'Not now',
                  onTap: onDismiss,
                  emphasised: false,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _CardButton(
                  label: 'Set reminder',
                  onTap: onConfirm,
                  emphasised: true,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _whenLine(AlarmIntent i) {
    final timeStr =
        '${i.hour.toString().padLeft(2, '0')}:${i.minute.toString().padLeft(2, '0')}';
    final cadence = switch (i.recurrence) {
      ReminderRecurrence.once => i.date != null ? _humanDate(i.date!) : 'today',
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

class _CardButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  final bool emphasised;

  const _CardButton({
    required this.label,
    required this.onTap,
    required this.emphasised,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = AppColors.isDark(context);

    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 44,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          color: emphasised
              ? AppColors.secondary
              : (isDark
                  ? Colors.white.withValues(alpha: 0.06)
                  : AppColors.glassFill(context)),
          border: emphasised
              ? null
              : Border.all(color: AppColors.glassBorder(context)),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: emphasised ? Colors.white : AppColors.label(context),
          ),
        ),
      ),
    );
  }
}
