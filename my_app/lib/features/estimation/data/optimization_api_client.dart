import 'dart:convert';

import 'package:my_app/core/config/api_config.dart';
import 'package:my_app/core/network/auth_http_client.dart';
import 'package:http/http.dart' as http;

import '../models/cutting_report.dart';
import '../models/optimization_error_text.dart';
import '../models/optimization_request.dart';
import '../models/section_recalculation.dart';

class OptimizationApiException implements Exception {
  final String message;
  final int? statusCode;
  final Object? detail;

  const OptimizationApiException(this.message, {this.statusCode, this.detail});

  @override
  String toString() => message;
}

/// How far a long running length optimization has got.
class OptimizationProgress {
  final int percent;
  final int elapsedSeconds;

  const OptimizationProgress({
    required this.percent,
    required this.elapsedSeconds,
  });
}

class OptimizationApiClient {
  final http.Client _httpClient;
  final Uri _endpointUri;
  final Uri _sectionRecalculationUri;
  final Duration _pollInterval;

  OptimizationApiClient({
    http.Client? httpClient,
    String? baseUrl,
    Duration pollInterval = const Duration(seconds: 5),
  }) : _httpClient = httpClient ?? AuthHttpClient(),
       _pollInterval = pollInterval,
       _endpointUri = Uri.parse(
         '${baseUrl ?? ApiConfig.baseUrl}/api/estimation/length-optimization',
       ),
       _sectionRecalculationUri = Uri.parse(
         '${baseUrl ?? ApiConfig.baseUrl}/api/optimization/recalculate-section',
       );

  Future<CuttingReport> fetchLengthOptimization(
    OptimizationRequest request, {
    void Function(OptimizationProgress progress)? onProgress,
  }) {
    final Map<String, dynamic> body =
        Map<String, dynamic>.from(request.toJson());
    // Large projects run in the background on the server; small ones still
    // come back with the report in this same response.
    body['async'] = true;
    return _postForReport(
      _endpointUri,
      body,
      unreachableMessage: 'Unable to reach local optimization service.',
      invalidJsonMessage: 'Optimization service returned invalid JSON.',
      failedStatusMessage: 'Optimization request failed with status',
      onProgress: onProgress,
    );
  }

  Future<CuttingReport> recalculateSection(
    SectionRecalculationRequest request,
  ) {
    return _postForReport(
      _sectionRecalculationUri,
      request.toJson(),
      unreachableMessage: 'Unable to reach local recalculation service.',
      invalidJsonMessage: 'Recalculation service returned invalid JSON.',
      failedStatusMessage: 'Recalculation request failed with status',
    );
  }

  Future<CuttingReport> _postForReport(
    Uri endpoint,
    Map<String, dynamic> body, {
    required String unreachableMessage,
    required String invalidJsonMessage,
    required String failedStatusMessage,
    void Function(OptimizationProgress progress)? onProgress,
  }) async {
    late final http.Response response;
    try {
      response = await _httpClient.post(
        endpoint,
        headers: const <String, String>{'Content-Type': 'application/json'},
        body: jsonEncode(body),
      );
    } on Exception catch (error) {
      // "Unable to reach local optimization service" means nothing to a user
      // whose phone simply lost signal, so the transport failure is named for
      // what it is.
      throw OptimizationApiException(
        OptimizationErrorText.forTransport(error).combined,
        detail: error,
      );
    }

    final Map<String, dynamic>? payload = _decodeObject(response.body);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final String? serverMessage = payload?['error'] as String?;
      throw OptimizationApiException(
        serverMessage != null
            ? OptimizationErrorText.explain(serverMessage).combined
            : OptimizationErrorText.forTransport(
                Exception(failedStatusMessage),
                statusCode: response.statusCode,
              ).combined,
        statusCode: response.statusCode,
        detail: payload?['detail'],
      );
    }

    if (payload == null) {
      // A 200 with a body we cannot parse is the service misbehaving, not the
      // user's data.
      throw OptimizationApiException(
        OptimizationErrorText.forTransport(
          Exception(invalidJsonMessage),
          statusCode: 502,
        ).combined,
      );
    }

    _notifyProgress(payload, onProgress);
    final String? jobStatus = payload['status'] as String?;
    final String? jobId = payload['jobId'] as String?;
    if (jobStatus == 'running' && jobId != null && jobId.isNotEmpty) {
      return _pollEstimationJob(
        jobId,
        invalidJsonMessage: invalidJsonMessage,
        failedStatusMessage: failedStatusMessage,
        onProgress: onProgress,
      );
    }

    final Object? reportRaw = payload['report'];
    final Map<String, dynamic> reportPayload =
        jobStatus == 'done' && reportRaw is Map<String, dynamic>
            ? reportRaw
            : payload;
    return _reportFromPayload(
      reportPayload,
      statusCode: response.statusCode,
    );
  }

  Future<CuttingReport> _pollEstimationJob(
    String jobId, {
    required String invalidJsonMessage,
    required String failedStatusMessage,
    void Function(OptimizationProgress progress)? onProgress,
  }) async {
    final Uri statusUri = Uri.parse('${_endpointUri.toString()}/jobs/$jobId');
    int transientFailures = 0;
    while (true) {
      await Future<void>.delayed(_pollInterval);
      late final http.Response response;
      try {
        response = await _httpClient.get(statusUri);
      } on Exception catch (error) {
        transientFailures += 1;
        if (transientFailures >= 30) {
          throw OptimizationApiException(
            OptimizationErrorText.forTransport(error).combined,
            detail: error,
          );
        }
        continue;
      }
      transientFailures = 0;
      final Map<String, dynamic>? payload = _decodeObject(response.body);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final String? serverMessage = payload?['error'] as String?;
        throw OptimizationApiException(
          serverMessage != null
              ? OptimizationErrorText.explain(serverMessage).combined
              : OptimizationErrorText.forTransport(
                  Exception(failedStatusMessage),
                  statusCode: response.statusCode,
                ).combined,
          statusCode: response.statusCode,
          detail: payload?['detail'] ?? payload,
        );
      }
      if (payload == null) {
        throw OptimizationApiException(
          OptimizationErrorText.forTransport(
            Exception(invalidJsonMessage),
            statusCode: 502,
          ).combined,
        );
      }
      _notifyProgress(payload, onProgress);
      final String? status = payload['status'] as String?;
      if (status == 'done') {
        final Object? reportRaw = payload['report'];
        if (reportRaw is Map<String, dynamic>) {
          return _reportFromPayload(reportRaw, statusCode: 200);
        }
        throw OptimizationApiException(
          OptimizationErrorText.forTransport(
            Exception(invalidJsonMessage),
            statusCode: 502,
          ).combined,
        );
      }
      if (status == 'failed') {
        final String serverMessage =
            payload['error'] as String? ?? failedStatusMessage;
        throw OptimizationApiException(
          OptimizationErrorText.explain(serverMessage).combined,
          statusCode: 500,
          detail: payload['detail'],
        );
      }
      // status == running: keep waiting. Large jobs can take minutes.
    }
  }

  CuttingReport _reportFromPayload(
    Map<String, dynamic> payload, {
    required int statusCode,
  }) {
    final CuttingReport report = CuttingReport.fromJson(payload);
    if (!report.ok) {
      throw OptimizationApiException(
        report.errors.isEmpty
            ? 'The calculation did not finish\nPull down to refresh and try '
                  'again. If it keeps happening, check the window sizes and the '
                  'unit first.'
            : OptimizationErrorText.friendlyAll(report.errors).join('\n\n'),
        statusCode: statusCode,
        detail: report.errors,
      );
    }
    return report;
  }

  void _notifyProgress(
    Map<String, dynamic> payload,
    void Function(OptimizationProgress progress)? onProgress,
  ) {
    if (onProgress == null) return;
    final Object? rawPercent = payload['progress'];
    final Object? rawElapsed = payload['elapsedSeconds'];
    if (rawPercent == null && rawElapsed == null) return;
    final int percent = rawPercent is num
        ? rawPercent.round().clamp(0, 100).toInt()
        : 0;
    final int elapsed = rawElapsed is num
        ? rawElapsed.round().clamp(0, 86400).toInt()
        : 0;
    onProgress(
      OptimizationProgress(percent: percent, elapsedSeconds: elapsed),
    );
  }

  Map<String, dynamic>? _decodeObject(String body) {
    if (body.trim().isEmpty) {
      return null;
    }

    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    } on FormatException {
      return null;
    }
    return null;
  }
}
