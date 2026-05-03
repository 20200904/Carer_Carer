import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'core/constants/app_config.dart';
import 'core/di/providers.dart';
import 'core/theme/app_theme.dart';
import 'core/routing/app_router.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Load all API keys from .env before anything else
  await AppConfig.load();

  // Reminder scheduling needs the device's IANA timezone so a "08:00" alarm
  // means 08:00 in the carer's wall-clock time after travel / DST changes.
  // Failure here only degrades reminder accuracy, never blocks startup.
  try {
    tzdata.initializeTimeZones();
    final localName = await FlutterTimezone.getLocalTimezone();
    tz.setLocalLocation(tz.getLocation(localName));
  } catch (e) {
    debugPrint('Timezone init failed, falling back to UTC: $e');
  }

  await Supabase.initialize(
    url: AppConfig.supabaseUrl,
    anonKey: AppConfig.supabaseAnonKey,
  );

  // Sign in anonymously so sessions save to Supabase even without a login flow
  if (Supabase.instance.client.auth.currentUser == null) {
    try {
      await Supabase.instance.client.auth.signInAnonymously();
    } catch (e) {
      debugPrint('Anonymous sign-in failed (enable it in Supabase dashboard): $e');
    }
  }

  final container = ProviderContainer();
  // Fire-and-forget: warm the local notifications plugin and run a first
  // burden check so a heavy week is flagged on cold start. Failure here must
  // never block app startup.
  unawaited(_bootstrapBurdenAlarm(container));

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const KeraApp(),
    ),
  );
}

Future<void> _bootstrapBurdenAlarm(ProviderContainer container) async {
  try {
    final alarm = container.read(burdenAlarmServiceProvider);
    await alarm.initialize();
    // Permission ask on first run; subsequent calls are cheap no-ops if granted.
    await alarm.requestPermission();
    await alarm.evaluateAndNotify();
  } catch (e) {
    debugPrint('Burden alarm bootstrap failed: $e');
  }
}

class KeraApp extends StatelessWidget {
  const KeraApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'Kera',
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: ThemeMode.system,
      routerConfig: appRouter,
      debugShowCheckedModeBanner: false,
    );
  }
}
