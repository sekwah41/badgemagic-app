import 'package:badgemagic/constants.dart';
import 'package:badgemagic/l10n/app_localizations.dart';
import 'package:badgemagic/others/localization_service.dart';
import 'package:badgemagic/providers/animation_badge_provider.dart';
import 'package:badgemagic/utils/badge_utils.dart';
import 'package:badgemagic/view/badge_group_screen.dart';
import 'package:badgemagic/view/widgets/draw_badge.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final localization = LocalizationService();
    await localization.init(const Locale('en'));
    GetIt.instance.registerSingleton(localization);
  });

  tearDown(GetIt.instance.reset);

  testWidgets('Parallel upload defaults off and can be toggled',
      (tester) async {
    addTearDown(tester.view.reset);
    await _openEditor(tester);
    final toggle = find.byType(Switch);
    expect(tester.widget<Switch>(toggle).value, isFalse);
    expect(find.text('Parallel upload'), findsOneWidget);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle).value, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Selects three-bit depth and restores it with the drawn shade',
      (tester) async {
    addTearDown(tester.view.reset);
    await _openEditor(tester);
    await tester.tap(find.byTooltip('Colour depth'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('3-bit brightness'));
    await tester.pumpAndSettle();
    final brightness = find.byTooltip('Drawing brightness');
    await tester.ensureVisible(brightness);
    await tester.tap(brightness);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Brightness 3'));
    await tester.pumpAndSettle();
    final badge = find.byType(BMBadge);
    await tester.tapAt(tester.getCenter(badge));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(const SizedBox());
    await _openEditor(tester);
    final canvas = tester.widget<BMBadge>(badge);
    expect(canvas.colorDepth, 3);
    expect(canvas.provider!.snapshotLevels().expand((row) => row), contains(3));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'Draws across both layouts, rearranges frames, and restores the stacked draft',
      (tester) async {
    addTearDown(tester.view.reset);

    List<List<bool>> drawing() =>
        tester.widget<BMBadge>(find.byType(BMBadge)).provider!.snapshot();

    await _openEditor(tester);
    final canvas = tester.getRect(find.byType(BMBadge));
    await tester.dragFrom(
        canvas.center - const Offset(45, 0), const Offset(90, 0));
    await tester.pump();
    final first = drawing();
    expect(
        first
            .any((row) => row[badgePanelColumns - 1] && row[badgePanelColumns]),
        isTrue);

    await tester.tap(find.byTooltip('Frame options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Duplicate frame'));
    await tester.pumpAndSettle();
    expect(drawing(), first);
    expect(find.byType(ChoiceChip), findsNWidgets(2));

    await tester.tap(find.byTooltip('Badge layout'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Top to bottom'));
    await tester.pumpAndSettle();
    final stacked = drawing();
    expect(stacked, hasLength(badgePanelRows * 2));
    expect(stacked.take(badgePanelRows),
        first.map((row) => row.take(badgePanelColumns)));
    expect(stacked.skip(badgePanelRows),
        first.map((row) => row.skip(badgePanelColumns)));

    final stackedCanvas = tester.getRect(find.byType(BMBadge));
    await tester.dragFrom(
        stackedCanvas.center - const Offset(0, 30), const Offset(0, 60));
    await tester.pump();
    final second = drawing();
    expect(
        List.generate(badgePanelColumns, (col) => col).any((col) =>
            second[badgePanelRows - 1][col] && second[badgePanelRows][col]),
        isTrue);

    await tester.tap(find.text('Preview'));
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.byType(BMBadge), findsNothing);
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();
    expect(drawing(), second);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(const SizedBox());

    await _openEditor(tester);
    expect(drawing(), stacked);
    expect(find.byType(ChoiceChip), findsNWidgets(2));
    await tester.tap(find.widgetWithText(ChoiceChip, '2'));
    await tester.pump();
    expect(drawing(), second);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Draws a straight line and places an image from the iOS clipboard',
      (tester) async {
    addTearDown(tester.view.reset);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const clipboard = MethodChannel('org.fossasia.badgemagic/image_clipboard');
    final messenger = tester.binding.defaultBinaryMessenger;
    final image = img.Image(width: 4, height: 4, numChannels: 4);
    image.setPixelRgba(0, 0, 0, 0, 0, 255);
    var pastes = 0;
    messenger.setMockMethodCallHandler(clipboard, (call) async {
      expect(call.method, 'readImage');
      pastes++;
      return img.encodePng(image);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(clipboard, null));

    await _openEditor(tester);
    final canvas = find.byType(BMBadge);
    final drawing = tester.widget<BMBadge>(canvas).provider!;

    Offset pixel(int row, int column) {
      final rect = tester.getRect(canvas);
      final geometry = BadgeUtils();
      final padding = geometry.getBadgeOffsetBackground(rect.size);
      final size = geometry.getBadgeSize(padding.key, padding.value, rect.size);
      final start = geometry.getCellStartCoordinate(
          padding.value, padding.key, size.value, size.key,
          columns: drawing.cols, rows: drawing.rows);
      final cellSize = size.value / drawing.cols;
      return rect.topLeft +
          Offset(start.key + (column + 0.3) * cellSize * 0.93,
              start.value + (row + 0.5) * cellSize);
    }

    await tester.tap(find.byTooltip('Draw line'));
    await tester.pump();
    final line = await tester.startGesture(pixel(2, 9));
    await line.moveTo(pixel(8, 18));
    await line.moveTo(pixel(7, 29));
    await line.up();
    await tester.pump();
    expect(drawing.snapshot()[2][9], isTrue);
    expect(drawing.snapshot()[7][29], isTrue);
    expect(drawing.snapshot()[8][18], isFalse);

    await tester.tap(find.byTooltip('Stamp image'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste image'));
    await tester.pumpAndSettle();
    expect(pastes, 1);
    await tester.tap(find.text('Add stamp'));
    await tester.pumpAndSettle();
    expect(drawing.isPlacingStamp, isTrue);
    await tester.tapAt(pixel(0, 0));
    await tester.pump();
    expect(drawing.getDrawViewGrid()[0][0], isTrue);
    expect(drawing.snapshot()[0][0], isFalse);
    await tester.tap(find.byTooltip('Place stamp'));
    await tester.pumpAndSettle();
    expect(drawing.snapshot()[0][0], isTrue);
    expect(drawing.snapshot()[7][29], isTrue);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}

Future<void> _openEditor(WidgetTester tester) async {
  tester.view.physicalSize = const Size(680, 320);
  tester.view.devicePixelRatio = 1;
  await tester.pumpWidget(ChangeNotifierProvider(
    create: (_) => AnimationBadgeProvider(),
    child: ScreenUtilInit(
      designSize: const Size(680, 320),
      builder: (_, child) => MaterialApp(
        home: child,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
      ),
      child: const BadgeGroupScreen(),
    ),
  ));
  await tester.pumpAndSettle();
}
