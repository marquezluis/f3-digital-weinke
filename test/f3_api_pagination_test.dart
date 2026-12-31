// test/f3_api_pagination_test.dart
// The F3 API's list endpoints take a zero-based pageIndex and reject any
// pageSize over 100 with a 400 (packages/api/src/lib/pagination.ts). This
// pins DW's page walk to that contract with a fake server that enforces it.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:f3_nation_app/services/f3_api_service.dart';

void main() {
  test('getLocations walks every page within the API page-size limit',
      () async {
    const total = 230;
    final seen = <Uri>[];

    final client = MockClient((request) async {
      seen.add(request.url);
      if (request.url.queryParameters.containsKey('page')) {
        return http.Response('unexpected "page" parameter', 400);
      }
      final pageIndex =
          int.parse(request.url.queryParameters['pageIndex'] ?? '-1');
      final pageSize =
          int.parse(request.url.queryParameters['pageSize'] ?? '0');
      if (pageIndex < 0 || pageSize < 1 || pageSize > 100) {
        return http.Response('{"message":"Input validation failed"}', 400);
      }
      final start = pageIndex * pageSize;
      final end = (start + pageSize).clamp(0, total);
      final locations = [
        for (var i = start; i < end; i++)
          {'id': i, 'locationName': 'AO $i', 'regionId': 1},
      ];
      return http.Response(
        jsonEncode({'locations': locations, 'totalCount': total}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final locations = await http.runWithClient(
      () => F3ApiService().getLocations(forceRefresh: true),
      () => client,
    );

    expect(locations, hasLength(total));
    expect(locations.first.name, 'AO 0');
    expect(locations.last.name, 'AO ${total - 1}');
    expect(seen.map((u) => u.queryParameters['pageIndex']),
        ['0', '1', '2']);
    expect(
      seen.every((u) => u.queryParameters['pageSize'] == '100'),
      isTrue,
    );
  });
}
