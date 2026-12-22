import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_app/features/estimation/data/optimization_api_client.dart';
import 'package:my_app/features/estimation/models/cutting_report.dart';
import 'package:my_app/features/estimation/models/optimization_request.dart';

void main() {
  OptimizationRequest emptyRequest() => const OptimizationRequest(
    projectId: 'project-1',
    context: 'estimation',
    displayUnit: 'ft',
    projectName: 'FL-01',
    projectLocation: 'sargani',
    windows: <OptimizationWindowRequest>[],
  );

  Map<String, Object?> okReport() => <String, Object?>{
    'ok': true,
    'context': 'estimation',
    'displayUnit': 'ft',
    'errors': <Object?>[],
    'sections': <Object?>[],
  };

  http.Response jsonResponse(Map<String, Object?> body, int status) {
    return http.Response(
      jsonEncode(body),
      status,
      headers: <String, String>{'content-type': 'application/json'},
    );
  }

  test('a running job is polled until its report comes back', () async {
    bool? sentAsync;
    int polls = 0;
    final MockClient client = MockClient((http.Request request) async {
      if (request.method == 'POST') {
        final Map<String, dynamic> body =
            jsonDecode(request.body) as Map<String, dynamic>;
        sentAsync = body['async'] as bool?;
        return jsonResponse(
          <String, Object?>{
            'ok': true,
            'jobId': 'job-1',
            'status': 'running',
          },
          202,
        );
      }
      expect(request.url.path, '/api/estimation/length-optimization/jobs/job-1');
      polls += 1;
      if (polls == 1) {
        return jsonResponse(
          <String, Object?>{
            'ok': true,
            'jobId': 'job-1',
            'status': 'running',
            'progress': 42,
            'elapsedSeconds': 17,
          },
          200,
        );
      }
      return jsonResponse(
        <String, Object?>{
          'ok': true,
          'jobId': 'job-1',
          'status': 'done',
          'progress': 100,
          'elapsedSeconds': 63,
          'report': okReport(),
        },
        200,
      );
    });
    final OptimizationApiClient api = OptimizationApiClient(
      httpClient: client,
      baseUrl: 'https://example.invalid',
      pollInterval: Duration.zero,
    );
    final List<OptimizationProgress> updates = <OptimizationProgress>[];

    final CuttingReport report = await api.fetchLengthOptimization(
      emptyRequest(),
      onProgress: updates.add,
    );

    expect(sentAsync, isTrue);
    expect(polls, 2);
    expect(report.ok, isTrue);
    expect(updates.map((OptimizationProgress p) => p.percent), <int>[42, 100]);
    expect(updates.last.elapsedSeconds, 63);
  });

  test('a failed job surfaces the server error', () async {
    final MockClient client = MockClient((http.Request request) async {
      if (request.method == 'POST') {
        return jsonResponse(
          <String, Object?>{
            'ok': true,
            'jobId': 'job-2',
            'status': 'running',
          },
          202,
        );
      }
      return jsonResponse(
        <String, Object?>{
          'ok': false,
          'error': 'estimation length optimization failed',
          'detail': <String, Object?>{'stderr': 'engine stopped'},
        },
        500,
      );
    });
    final OptimizationApiClient api = OptimizationApiClient(
      httpClient: client,
      baseUrl: 'https://example.invalid',
      pollInterval: Duration.zero,
    );

    await expectLater(
      api.fetchLengthOptimization(emptyRequest()),
      throwsA(isA<OptimizationApiException>()),
    );
  });

  test('an old server returning the report directly still works', () async {
    int polls = 0;
    final MockClient client = MockClient((http.Request request) async {
      if (request.method == 'POST') {
        return jsonResponse(okReport(), 200);
      }
      polls += 1;
      return jsonResponse(<String, Object?>{}, 404);
    });
    final OptimizationApiClient api = OptimizationApiClient(
      httpClient: client,
      baseUrl: 'https://example.invalid',
      pollInterval: Duration.zero,
    );

    final CuttingReport report = await api.fetchLengthOptimization(emptyRequest());

    expect(report.ok, isTrue);
    expect(polls, 0);
  });
}
