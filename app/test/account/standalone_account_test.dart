import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/links/page_links.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/account_state.dart';
import 'package:dsh_app/ui/account/account_page.dart';
import 'package:dsh_app/ui/onboarding/connect_page.dart';
import 'package:dsh_app/ui/phone/phone_control_screen.dart';
import 'package:dsh_app/ui/settings/index/settings_pages.dart';
import 'package:dsh_app/ui/settings/settings_screen.dart';
import 'package:dsh_app/ui/theme/theme.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget wrap(Widget child, {bool standaloneIos = true}) {
    return ProviderScope(
      overrides: [
        standaloneIosProvider.overrideWithValue(standaloneIos),
      ],
      child: MaterialApp(
        theme: buildLightTheme(),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('zh'),
        home: child,
      ),
    );
  }

  testWidgets('standalone iOS AccountPage shows API key + platform link and never starts engine sign-in', (tester) async {
    await tester.pumpWidget(wrap(const AccountPage()));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('standalone-open-deepseek-platform')), findsOneWidget);
    expect(find.textContaining('不等于应用已登录'), findsOneWidget);

    final container = ProviderScope.containerOf(tester.element(find.byType(AccountPage)));
    expect(container.read(accountApiProvider), isNull);
    final res = await container.read(accountProvider.notifier).signIn();
    expect(res, SignInResult.failed);
  });

  testWidgets('standalone iOS ConnectPage offers skippable key entry + platform link', (tester) async {
    var doneCalled = false;
    await tester.pumpWidget(wrap(ConnectPage(onDone: () => doneCalled = true)));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('standalone-enter-api-key')), findsOneWidget);
    expect(find.byKey(const ValueKey('standalone-platform-link')), findsOneWidget);
    expect(find.textContaining('网页登录'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('standalone-skip-key')));
    await tester.pumpAndSettle();
    expect(doneCalled, isTrue);
  });

  testWidgets('standalone iOS PhoneControlScreen disables unsupported phone control', (tester) async {
    await tester.pumpWidget(wrap(const PhoneControlScreen()));
    await tester.pumpAndSettle();

    expect(find.textContaining('暂不支持手机操控'), findsOneWidget);
  });

  testWidgets('standalone iOS restricts settings hub and page links', (tester) async {
    await tester.pumpWidget(wrap(const SettingsScreen()));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settings-standalone-members')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-standalone-account')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-standalone-about')), findsOneWidget);

    final container = ProviderScope.containerOf(tester.element(find.byType(SettingsScreen)));
    final resolver = container.read(pageLinkResolverProvider);
    expect(resolver('phone', null), isNull);
    expect(resolver('engine', null), isNull);
    expect(resolver('remote', null), isNull);
    expect(resolver('plugins', null), isNull);
    expect(isStandaloneIosAllowedLink('phone'), isFalse);
    expect(isStandaloneIosAllowedLink('about'), isTrue);
    expect(isStandaloneIosAllowedLink('account'), isTrue);
    expect(isStandaloneIosAllowedLink('family-pocket'), isTrue);
  });
}
