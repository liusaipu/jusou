import 'resource_source.dart';

/// 远程搜索结果的内存短 TTL 缓存（默认 5 分钟）。
/// key 由调用方给定（通常为查询词，缓存实例本身按源隔离），
/// 进程生命周期内有效；加载失败的结果不缓存。
class SearchResultCache {
  SearchResultCache({this.ttl = const Duration(minutes: 5)});

  final Duration ttl;
  final Map<String, _CacheEntry> _entries = {};

  Future<SourceSearchResult> search(
    String key,
    Future<SourceSearchResult> Function() load,
  ) async {
    final now = DateTime.now();
    final cached = _entries[key];
    if (cached != null && now.isBefore(cached.expiresAt)) {
      return cached.result;
    }

    final result = await load();
    _entries[key] = _CacheEntry(result, now.add(ttl));
    return result;
  }
}

class _CacheEntry {
  final SourceSearchResult result;
  final DateTime expiresAt;

  const _CacheEntry(this.result, this.expiresAt);
}
