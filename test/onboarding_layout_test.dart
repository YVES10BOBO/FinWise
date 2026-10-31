import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:finewise/l10n/app_localizations.dart';
import 'package:finewise/providers/currency_provider.dart';
import 'package:finewise/providers/locale_provider.dart';
import 'package:finewise/screens/onboarding/financial_questionnaire_screen.dart';

/// The "Set up FinWise" screen showed "Right overflowed by 7.5 pixels" on
/// phones: a long currency name didn't fit beside the icon and arrow. Draw it
/// at a small phone width, in both languages, with the longest currency
/// name selected, and fail on any overflow.
void main() {
  for (final lang in ['en', 'rw']) {
    testWidgets('Set up FinWise fits a 360-wide phone ($lang)',
        (tester) async {
      SharedPreferences.setMockInitialValues({
        // Already onboarded, so the saved currency is shown pre-selected.
        'onboarding_complete': true,
        'currency_code': 'XAF', // "Central African CFA Franc" — the longest
        'user_name': 'Alexandrine Uwimana',
      });
      tester.view.physicalSize = const Size(360 * 3, 780 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      // In the app the currency has loaded long before onboarding opens.
      final currency = CurrencyProvider();
      await tester.pump();
      expect(currency.code, 'XAF');

      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: currency,
        child: MaterialApp(
          locale: Locale(lang),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            ...kinyarwandaFallbacks,
          ],
          home: const FinancialQuestionnaireScreen(),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.textContaining('(XAF)'), findsWidgets,
          reason: 'the saved currency should be shown in the field');
      expect(tester.takeException(), isNull);
    });
  }
}
