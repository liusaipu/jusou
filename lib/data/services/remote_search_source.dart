import 'dart:convert';

import 'package:dio/dio.dart';

import '../models/resource.dart';
import 'dio_factory.dart';
import 'resource_source.dart';
import 'search_result_cache.dart';

/// 通用远程搜索源，兼容 PanSou（github.com/fish2018/pansou）协议：
/// 优先 POST /api/search {"kw": "..."}，对只支持旧式 GET /api/search?kw=
/// 的源自动回退，两种方式的响应格式一致（data.merged_by_type / data.results）。
class RemoteSearchSource implements ResourceSource {
  final String baseUrl;
  final int maxResults;

  /// PanSou 开启认证时需要的 JWT（Authorization: Bearer），默认关闭。
  final String? authToken;
  final Dio? _dio;

  RemoteSearchSource({
    this.baseUrl = '',
    this.maxResults = 120,
    this.authToken,
    Dio? dio,
  }) : _dio = dio;

  @override
  String get id {
    final trimmed = baseUrl.trim();
    if (trimmed.isEmpty) return 'remote:generic';
    final uri = Uri.tryParse(
      trimmed.contains('://') ? trimmed : 'https://$trimmed',
    );
    final host = uri?.host ?? '';
    return host.isEmpty ? 'remote:generic' : 'remote:generic:$host';
  }

  @override
  String get label => '远程搜索';

  @override
  int get trustScore => 64;

  SearchResultCache? _resultCache;
  SearchResultCache get _cache => _resultCache ??= SearchResultCache();

  @override
  Future<SourceSearchResult> search(String query) {
    if (baseUrl.isEmpty) {
      return Future.value(
        SourceSearchResult(
          sourceId: id,
          sourceLabel: label,
          resources: const [],
          total: 0,
          elapsedMs: 0,
        ),
      );
    }
    final kw = query.trim();
    return _cache.search(kw, () => _searchRemote(kw));
  }

  Future<SourceSearchResult> _searchRemote(String kw) async {
    final dio = _dio ?? DioFactory.create(baseUrl: baseUrl);

    final stopwatch = Stopwatch()..start();
    var response = await _postSearch(dio, kw);
    final status = response.statusCode ?? 0;

    Map<String, dynamic> body;
    if (status >= 400) {
      // 旧式源只暴露 GET /api/search?kw=，POST 返回 404/405 等明确失败时回退。
      response = await _getSearch(dio, kw);
      body = _decodeResponse(response.data);
    } else {
      try {
        body = _decodeResponse(response.data);
      } on FormatException {
        response = await _getSearch(dio, kw);
        body = _decodeResponse(response.data);
      }
    }
    final resources = _parseResources(body).take(maxResults).toList();

    stopwatch.stop();
    return SourceSearchResult(
      sourceId: id,
      sourceLabel: label,
      resources: resources,
      total: resources.length,
      elapsedMs: stopwatch.elapsedMilliseconds,
    );
  }

  Future<Response<dynamic>> _postSearch(Dio dio, String kw) {
    return dio.post<dynamic>(
      '/api/search',
      data: {'kw': kw},
      options: _requestOptions(),
    );
  }

  Future<Response<dynamic>> _getSearch(Dio dio, String kw) {
    return dio.get<dynamic>(
      '/api/search',
      queryParameters: {'kw': kw},
      options: _requestOptions(),
    );
  }

  Options _requestOptions() {
    final token = authToken?.trim();
    return Options(
      responseType: ResponseType.json,
      validateStatus: (status) => status != null && status < 500,
      headers: token != null && token.isNotEmpty
          ? {'Authorization': 'Bearer $token'}
          : null,
    );
  }

  Map<String, dynamic> _decodeResponse(dynamic data) {
    if (data is Map<String, dynamic>) return data;
    if (data is String && data.trim().isNotEmpty) {
      if (_looksLikeHtml(data)) {
        throw const FormatException(
          '远程地址返回的是网页，不是 Jusou JSON API。请使用 PanSou 兼容接口'
          '（POST /api/search 或 GET /api/search?kw=...），或为该站点添加专用适配器。',
        );
      }
      final decoded = jsonDecode(data);
      if (decoded is Map<String, dynamic>) return decoded;
    }
    return const {};
  }

  bool _looksLikeHtml(String text) {
    final trimmed = text.trimLeft().toLowerCase();
    return trimmed.startsWith('<!doctype html') ||
        trimmed.startsWith('<html') ||
        trimmed.contains('<body');
  }

  Iterable<Resource> _parseResources(Map<String, dynamic> body) sync* {
    final data = body['data'];
    if (data is! Map<String, dynamic>) return;

    final mergedByType = data['merged_by_type'];
    if (mergedByType is Map<String, dynamic>) {
      for (final entry in mergedByType.entries) {
        final provider = entry.key;
        final items = entry.value;
        if (items is! List) continue;

        for (final item in items.whereType<Map<String, dynamic>>()) {
          final resource = _resourceFromItem(provider, item);
          if (resource != null) yield resource;
        }
      }
      return;
    }

    final results = data['results'] ?? data['items'];
    if (results is List) {
      for (final item in results.whereType<Map<String, dynamic>>()) {
        final resource = _resourceFromItem('remote', item);
        if (resource != null) yield resource;
      }
    }
  }

  Resource? _resourceFromItem(String provider, Map<String, dynamic> item) {
    final shareUrl = _stringValue(item['url'] ?? item['share_url']);
    if (shareUrl == null || shareUrl.isEmpty) return null;

    final note = _stringValue(item['note'] ?? item['title']) ?? shareUrl;
    final title = _cleanTitle(note);
    if (title.isEmpty) return null;

    final source = _stringValue(item['source']) ?? provider;
    final images = item['images'];
    final posterUrl = images is List && images.isNotEmpty
        ? _stringValue(images.first)
        : null;

    return Resource(
      id: 'remote_${base64Url.encode(utf8.encode(shareUrl)).replaceAll('=', '')}',
      title: title,
      year: _extractYear(note),
      type: _guessType(note),
      episodeCount: _extractEpisodeCount(note),
      posterUrl: posterUrl,
      shareUrl: shareUrl,
      sharePwd: _stringValue(item['password']),
      fileSize: _extractFileSize(note),
      source: 'remote:$source',
      updatedAt: _parseDateTime(item['datetime']),
      mergedSources: [id],
    );
  }

  String _cleanTitle(String note) {
    var text = note
        .replaceAll('&amp;', '&')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceFirst(RegExp(r'^资源标题[:：]\s*'), '')
        .replaceFirst(RegExp(r'^【标题】[:：]\s*'), '')
        .trim();

    for (final separator in ['📁', '🏷', '💾', '⬇️', '|']) {
      final index = text.indexOf(separator);
      if (index > 0) {
        text = text.substring(0, index).trim();
      }
    }

    if (text.startsWith('#')) {
      final match = RegExp(r'^[#\S]+\s*(.+)$').firstMatch(text);
      text = match?.group(1)?.trim() ?? text;
    }

    if (text.length > 80) {
      text = '${text.substring(0, 80).trim()}...';
    }
    return text;
  }

  String _guessType(String text) {
    final lower = text.toLowerCase();
    if (lower.contains('电视剧') ||
        lower.contains('国产剧') ||
        lower.contains('短剧') ||
        lower.contains('集全') ||
        RegExp(r'\d+\s*集').hasMatch(lower)) {
      return 'tv';
    }
    return 'movie';
  }

  String? _extractYear(String text) {
    return RegExp(r'(19\d{2}|20\d{2})').firstMatch(text)?.group(1);
  }

  int? _extractEpisodeCount(String text) {
    final match = RegExp(r'(\d+)\s*集').firstMatch(text);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  String? _extractFileSize(String text) {
    return RegExp(
      r'\d+(?:\.\d+)?\s*(?:GB|MB|TB)',
      caseSensitive: false,
    ).firstMatch(text)?.group(0);
  }

  DateTime _parseDateTime(dynamic value) {
    final text = _stringValue(value);
    if (text == null || text.startsWith('0001-')) return DateTime(1970);
    return DateTime.tryParse(text) ?? DateTime(1970);
  }

  String? _stringValue(dynamic value) {
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }
}
