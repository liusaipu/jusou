import 'dart:io';

import 'package:dio/dio.dart';
import 'package:jusou/data/services/remote_search_source.dart';

/// 端到端验证 RemoteSearchSource 对真实 PanSou 实例的搜索。
/// 用法: dart run tool/pansou_integration.dart [baseUrl] [keyword]
Future<void> main(List<String> args) async {
  final baseUrl = args.isNotEmpty ? args[0] : 'https://so.252035.xyz';
  final query = args.length > 1 ? args[1] : '教父';

  final dio = Dio(BaseOptions(baseUrl: baseUrl));
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (options, handler) {
        final body = options.data;
        stdout.writeln(
          '-> ${options.method} ${options.baseUrl}${options.path}'
          '${options.queryParameters.isNotEmpty ? ' query=${options.queryParameters}' : ''}'
          '${body != null ? ' body=$body' : ''}',
        );
        handler.next(options);
      },
      onResponse: (response, handler) {
        final data = response.data;
        Object? total;
        if (data is Map<String, dynamic>) {
          final payload = data['data'];
          if (payload is Map<String, dynamic>) total = payload['total'];
        }
        stdout.writeln(
          '<- ${response.statusCode} ${response.requestOptions.method}'
          ' total=$total',
        );
        handler.next(response);
      },
    ),
  );

  final source = RemoteSearchSource(baseUrl: baseUrl, dio: dio);
  final result = await source.search(query);

  stdout.writeln(
    'parsed: sourceId=${result.sourceId} total=${result.total}'
    ' elapsed=${result.elapsedMs}ms',
  );
  for (final resource in result.resources.take(8)) {
    stdout.writeln(
      '  - ${resource.title}\n'
      '    url=${resource.shareUrl} pwd=${resource.sharePwd ?? ''}'
      ' source=${resource.source} updatedAt=${resource.updatedAt}',
    );
  }

  if (result.resources.isEmpty) {
    stderr.writeln('FAIL: no resources parsed');
    exitCode = 1;
  }
}
