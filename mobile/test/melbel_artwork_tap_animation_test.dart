import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/widgets/melbel_artwork.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:proplan_va/widgets/streak_widgets.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
      'MelbelArtwork animates on tap (bounce + sparkles + meo~ cue on cat assets) and settles cleanly',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const Scaffold(
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                MelbelArtwork(
                  key: ValueKey('cat_art'),
                  asset: MelbelAssets.summaryCatChecklist,
                  width: 120,
                  height: 80,
                  semanticLabel: 'Mèo danh sách',
                ),
                SizedBox(height: 16),
                MelbelArtwork(
                  key: ValueKey('obj_art'),
                  asset: MelbelAssets.sharedCalendar,
                  width: 80,
                  height: 60,
                  semanticLabel: 'Lịch Melbel',
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('meo~'), findsNothing);

    final catFinder = find.byKey(const ValueKey('cat_art'));
    final beforeTransforms = tester
        .widgetList<Transform>(
          find.descendant(of: catFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();

    await tester.tap(catFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    final midTransforms = tester
        .widgetList<Transform>(
          find.descendant(of: catFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();

    expect(find.text('meo~'), findsOneWidget);
    expect(midTransforms, isNot(equals(beforeTransforms)));

    // Advance past the 1100ms cue timer and 650ms sparkle animation.
    await tester.pump(const Duration(milliseconds: 1200));
    await tester.pumpAndSettle();
    expect(find.text('meo~'), findsNothing);

    // Non-cat artwork also animates cleanly without adding meo~ text.
    final objFinder = find.byKey(const ValueKey('obj_art'));
    final objBefore = tester
        .widgetList<Transform>(
          find.descendant(of: objFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();

    await tester.tap(objFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    final objMid = tester
        .widgetList<Transform>(
          find.descendant(of: objFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();

    expect(objMid, isNot(equals(objBefore)));
    expect(find.text('meo~'), findsNothing);

    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'MelbelArtwork nested inside InkWell animates without stealing parent tap',
      (tester) async {
    var parentTapCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: Center(
            child: InkWell(
              key: const ValueKey('parent_card'),
              onTap: () => parentTapCount++,
              child: const Padding(
                padding: EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MelbelArtwork(
                      key: ValueKey('nested_art'),
                      asset: MelbelAssets.diaryCatPodium,
                      width: 80,
                      height: 60,
                    ),
                    Text('Mở chi tiết'),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final nestedFinder = find.byKey(const ValueKey('nested_art'));
    final beforeTransforms = tester
        .widgetList<Transform>(
          find.descendant(of: nestedFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();

    await tester.tap(nestedFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    final midTransforms = tester
        .widgetList<Transform>(
          find.descendant(of: nestedFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();

    expect(parentTapCount, 1);
    expect(midTransforms, isNot(equals(beforeTransforms)));

    await tester.pump(const Duration(milliseconds: 1200));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'MelbelPackIcon bounceOnTap and MelbelCatEarAvatar animate smoothly on tap',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const Scaffold(
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                MelbelPackIcon(
                  'paw_done',
                  key: ValueKey('paw_pop'),
                  size: 36,
                  bounceOnTap: true,
                ),
                SizedBox(height: 16),
                MelbelCatEarAvatar(
                  key: ValueKey('cat_ear_avatar'),
                  displayName: 'Minh',
                  size: 64,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final pawFinder = find.byKey(const ValueKey('paw_pop'));
    final pawBefore = tester
        .widgetList<Transform>(
          find.descendant(of: pawFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();

    await tester.tap(pawFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final pawMid = tester
        .widgetList<Transform>(
          find.descendant(of: pawFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();
    expect(pawMid, isNot(equals(pawBefore)));
    await tester.pumpAndSettle();

    final avatarFinder = find.byKey(const ValueKey('cat_ear_avatar'));
    final avatarBefore = tester
        .widgetList<Transform>(
          find.descendant(of: avatarFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();

    await tester.tap(avatarFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    final avatarMid = tester
        .widgetList<Transform>(
          find.descendant(of: avatarFinder, matching: find.byType(Transform)),
        )
        .map((t) => t.transform.storage.toList())
        .toList();
    expect(avatarMid, isNot(equals(avatarBefore)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Closet outfit slots and hero podium animate on tap inside MelbelStreakJournalBody',
      (tester) async {
    var clock = DateTime(2026, 10, 1, 9);
    final streak = StreakProvider(ownerId: 'tap_closet', now: () => clock);
    await streak.restore();
    for (var i = 0; i < 30; i++) {
      await streak.recordFocusActivity(seconds: 180);
      clock = clock.add(const Duration(days: 1));
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: MelbelStreakJournalBody(
            streak: streak,
            padding: const EdgeInsets.all(14),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Hero podium Melbel starts with open round eyes (neutral) before petting,
    // switches to happy closed smiling eyes (^ ^) on tap, then relaxes cleanly.
    final heroCat = find.byWidgetPredicate(
      (w) => w is MelbelMascot && w.pose == MelbelPose.proudScarf,
    );
    expect(heroCat, findsOneWidget);
    expect(
      find.descendant(
        of: heroCat,
        matching: find.byKey(const ValueKey('black_neutral')),
      ),
      findsOneWidget,
    );

    await tester.tap(heroCat);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(
      find.descendant(
        of: heroCat,
        matching: find.byKey(const ValueKey('black_happy')),
      ),
      findsOneWidget,
    );
    expect(
      MelbelMascot.companionWhispers
          .any((w) => find.text(w).evaluate().isNotEmpty),
      isTrue,
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: heroCat,
        matching: find.byKey(const ValueKey('black_neutral')),
      ),
      findsOneWidget,
    );

    // Closet outfit slots animate cleanly for both unlocked and locked states.
    final unlockedSlot = find.text('Th1 · Khăn Len Khởi Đầu');
    await tester.scrollUntilVisible(
      unlockedSlot,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    await tester.tap(unlockedSlot);
    await tester.pump(const Duration(milliseconds: 120));
    expect(streak.equippedOutfitMonth, 1);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Th2 · 60n'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });
}
