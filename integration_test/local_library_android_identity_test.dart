import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:liber/local/library_access.dart';
import 'package:liber/local/platform_library_access.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('SAF tree comparisons follow root URI identity', (tester) async {
    const provider = 'content://com.example.books';
    const selected = '$provider/tree/primary%3AB';
    final access = PlatformLibraryAccess();
    for (final alias in [
      '$selected/',
      '$provider//tree//primary%3AB/document/other',
      '$provider/%74ree/primary:B?ignored=1',
    ]) {
      expect(
        await access.sameAndroidTree(alias, selected),
        isTrue,
        reason: alias,
      );
    }
    expect(
      await access.sameAndroidTree('$provider/tree/%FF', selected),
      isNull,
    );
    expect(
      await access.sameAndroidTree('$provider/document/retired', selected),
      isFalse,
    );
    expect(
      await access.sameAndroidTree('$provider/tree/other', selected),
      isFalse,
    );
    const raw = r'content://com.example.books/tree/B \%2E%2E';
    const canonical = '$provider/tree/B%20%5C..';
    expect(Uri.parse(raw).path, '/tree/'); // Dart normalizes this differently.
    expect(await access.sameAndroidTree(raw, canonical), isTrue);
    expect(
      await access.sameAndroidTree(
        'content://com.example%2Bbooks/tree/B',
        'content://com.example+books/tree/B',
      ),
      isTrue,
    );
    expect(
      await access.sameAndroidTree('$provider/tree/%FF', canonical),
      isNull,
    );
    expect(
      await access.sameAndroidTree('content://other/tree/%FF', canonical),
      isFalse,
    );
    expect(
      await access.sameAndroidTree(
        'content://Com.example.books/tree/%FF',
        canonical,
      ),
      isFalse,
    );
    expect(
      await access.sameAndroidTree(
        '$provider/document/retired',
        '$provider/tree/%FF',
      ),
      isNull,
    );
    expect(
      await access.sameAndroidTree(
        '$provider/tree/%EF%BF%BD',
        '$provider/tree/\uFFFD',
      ),
      isTrue,
    );
  }, skip: !Platform.isAndroid);

  testWidgets(
    'SAF document IDs containing U+FFFD reserve aliases across trees',
    skip: !Platform.isAndroid,
    (tester) async {
      // Comparison needs neither a provider nor a grant; use the real channel.
      const provider = 'content://com.example.books';
      const stored = '$provider/tree/old/document';
      const encodedId = 'book+%EF%BF%BD%25.txt';
      const encodedAlias = '$stored/$encodedId';
      const literalAlias = '$stored/book%2b\uFFFD%25.txt';
      const key = 'book+\uFFFD%.txt';

      final matches = await PlatformLibraryAccess().matchingAndroidDocuments(
        [
          encodedAlias,
          literalAlias,
          '$stored/book+%FF%25.txt', // Invalid UTF-8, not a literal U+FFFD.
          '$provider/tree/%EF%BF/document/$encodedId', // Truncated tree ID.
          '$stored/book%20%EF%BF%BD%25.txt', // A space is not a plus.
          '$stored/book+%25EF%25BF%25BD%25.txt', // Decode escapes only once.
          '$encodedAlias/trailing',
        ],
        const [
          LibraryFileReference(
            kind: LibraryLocationKind.android,
            locator: '$provider/tree/selected/document/$encodedId',
            key: key,
            name: key,
            directory: false,
          ),
        ],
      );

      expect(matches, {encodedAlias: key, literalAlias: key});
    },
  );
}
