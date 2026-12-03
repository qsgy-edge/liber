import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:liber/local/library_access.dart';
import 'package:liber/local/platform_library_access.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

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
