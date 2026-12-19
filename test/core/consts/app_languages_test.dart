import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/core/consts/app_consts.dart';

void main() {
  test('a device starts in its own language when the app has it, in English otherwise', () {
    expect(AppConsts.languageNameFor(const Locale('zh', 'CN')), '简体中文');
    expect(
      AppConsts.languageNameFor(const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant', countryCode: 'TW')),
      '简体中文',
    );
    expect(AppConsts.languageNameFor(const Locale('de', 'AT')), 'Deutsch');
    expect(AppConsts.languageNameFor(const Locale('en', 'GB')), 'English');
    expect(AppConsts.languageNameFor(const Locale('fr', 'FR')), AppConsts.fallbackLanguageName);
  });

  test('every language in the settings has its bundle', () {
    expect(AppConsts.languages.keys, contains(AppConsts.fallbackLanguageName));
    for (final locale in AppConsts.languages.values) {
      final bundle = File('assets/translations/${locale.languageCode}.json');
      expect(bundle.existsSync(), isTrue, reason: '${bundle.path} is missing');
    }
  });
}
