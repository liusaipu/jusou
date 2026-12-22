import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jusou/data/models/link_validation.dart';
import 'package:jusou/data/models/local_library.dart';
import 'package:jusou/data/models/resource.dart';
import 'package:jusou/data/services/alipansou_search_source.dart';
import 'package:jusou/data/services/link_validator.dart';
import 'package:jusou/data/services/local_library_service.dart';
import 'package:jusou/data/services/resource_aggregator.dart';
import 'package:jusou/data/services/resource_deduper.dart';
import 'package:jusou/data/services/resource_key.dart';
import 'package:jusou/data/services/remote_search_source.dart';
import 'package:jusou/data/services/resource_service.dart';
import 'package:jusou/data/services/resource_source.dart';
import 'package:jusou/data/services/resource_filter_service.dart';
import 'package:jusou/data/services/resource_text_normalizer.dart';
import 'package:jusou/data/services/share_link_parser.dart';
import 'package:path/path.dart' as p;

void main() {
  group('ResourceTextNormalizer', () {
    test('matches common variant characters in Chinese titles', () {
      const normalizer = ResourceTextNormalizer();

      expect(normalizer.titleKey('狂飚'), '狂飙');
      expect(normalizer.keywordMatchScore('狂飚', '狂飙'), 40);
      expect(normalizer.searchQueryVariants('狂飚'), ['狂飚', '狂飙']);
    });
  });

  group('ShareLinkParser', () {
    test('normalizes Aliyun and Alipan links to the same share id', () {
      const parser = ShareLinkParser();

      final aliyun = parser.parse(
        'https://www.aliyundrive.com/s/abc123?foo=bar',
      );
      final alipan = parser.parse('https://www.alipan.com/s/abc123');

      expect(aliyun.provider, 'aliyun');
      expect(alipan.provider, 'aliyun');
      expect(aliyun.shareId, alipan.shareId);
      expect(aliyun.canonicalUrl, alipan.canonicalUrl);
    });

    test('recognizes common cloud drive providers from remote results', () {
      const parser = ShareLinkParser();

      expect(parser.parse('https://drive.uc.cn/s/abc123').provider, 'uc');
      expect(
        parser.parse('https://pan.xunlei.com/s/abc123?pwd=1234').provider,
        'xunlei',
      );
      expect(
        parser.parse('https://115cdn.com/s/abc123?password=1234').provider,
        '115',
      );
      expect(parser.parse('https://123pan.com/s/abc123').provider, '123');
    });
  });

  group('LinkValidator', () {
    test('rejects demo placeholder share links from seed data', () async {
      const validator = LinkValidator();

      final validation = await validator.validate(
        _resource(
          id: 'seed',
          title: '狂飙',
          shareUrl: 'https://www.aliyundrive.com/s/example5',
          source: 'local',
        ),
      );

      expect(validation.level, LinkValidationLevel.invalid);
    });

    test('falls back to GET when HEAD cannot confirm reachability', () async {
      final dio = Dio()
        ..httpClientAdapter = _FakeHttpClientAdapter((options) {
          if (options.method == 'HEAD') {
            return ResponseBody.fromString('', 405);
          }
          return ResponseBody.fromString('', 200);
        });
      final validator = LinkValidator(dio: dio, enableNetworkCheck: true);

      final validation = await validator.validate(
        _resource(
          id: 'share',
          title: '繁花',
          shareUrl: 'https://www.alipan.com/s/fanhua123',
          source: 'local',
        ),
      );

      expect(validation.level, LinkValidationLevel.httpReachable);
    });
  });

  group('Resource', () {
    test('round trips validation and merged metadata from json', () {
      final checkedAt = DateTime(2026, 1, 2, 3, 4);

      final resource = Resource.fromJson({
        'id': 'resource',
        'title': '繁花',
        'share_url': 'https://www.alipan.com/s/fanhua123',
        'source': 'local',
        'updated_at': DateTime(2026).toIso8601String(),
        'quality_score': 88.5,
        'duplicate_count': 3,
        'merged_sources': ['local', 'remote'],
        'validation': {
          'level': 'httpReachable',
          'reason': '链接页面可访问',
          'checked_at': checkedAt.toIso8601String(),
        },
      });

      expect(resource.qualityScore, 88.5);
      expect(resource.duplicateCount, 3);
      expect(resource.mergedSources, ['local', 'remote']);
      expect(resource.validation?.level, LinkValidationLevel.httpReachable);
      expect(resource.validation?.checkedAt, checkedAt);
    });

    test('normalizes common resource types from json', () {
      final documentary = Resource.fromJson({
        'title': '地球脉动',
        'type': '纪录片',
        'share_url': 'https://www.alipan.com/s/doc123',
      });
      final variety = Resource.fromJson({
        'title': '声生不息',
        'type': 'variety',
        'share_url': 'https://www.alipan.com/s/show123',
      });

      expect(documentary.type, 'documentary');
      expect(variety.type, 'variety');
    });
  });

  group('ResourceKey', () {
    test('uses canonical share identity for link variants', () {
      final aliyun = _resource(
        id: 'a',
        title: '狂飙',
        shareUrl: 'https://www.aliyundrive.com/s/same123?pwd=abcd',
        source: 'local',
      );
      final alipan = _resource(
        id: 'b',
        title: '狂飙',
        shareUrl: 'https://www.alipan.com/s/same123',
        source: 'remote',
      );

      expect(ResourceKey.forResource(aliyun), ResourceKey.forResource(alipan));
    });
  });

  group('ResourceAggregator', () {
    test('dedupes the same share from multiple sources', () async {
      final aggregator = ResourceAggregator(
        sources: [
          _FakeSource(
            id: 'source_a',
            label: 'source_a',
            trustScore: 70,
            resources: [
              _resource(
                id: 'a',
                title: '流浪地球2',
                shareUrl: 'https://www.aliyundrive.com/s/abc123',
                source: 'source_a',
              ),
            ],
          ),
          _FakeSource(
            id: 'source_b',
            label: 'source_b',
            trustScore: 60,
            resources: [
              _resource(
                id: 'b',
                title: '流浪地球2 阿里云盘',
                shareUrl: 'https://www.alipan.com/s/abc123',
                source: 'source_b',
              ),
            ],
          ),
        ],
      );

      final result = await aggregator.search('流浪地球2');

      expect(result.totalBeforeDedupe, 2);
      expect(result.total, 1);
      expect(result.resources.single.duplicateCount, 2);
      expect(
        result.resources.single.mergedSources,
        containsAll(['source_a', 'source_b']),
      );
    });

    test('dedupes repeated link variants from search results', () async {
      final aggregator = ResourceAggregator(
        sources: [
          _FakeSource(
            id: 'source_a',
            label: 'source_a',
            trustScore: 70,
            resources: [
              _resource(
                id: 'a',
                title: '狂飙',
                shareUrl: 'https://www.aliyundrive.com/s/same123?pwd=abcd',
                source: 'source_a',
              ),
              _resource(
                id: 'b',
                title: '狂飙 阿里云盘',
                shareUrl: 'https://www.alipan.com/s/same123',
                source: 'source_a',
              ),
            ],
          ),
        ],
      );

      final result = await aggregator.search('狂飙');

      expect(result.totalBeforeDedupe, 2);
      expect(result.total, 1);
      expect(result.resources.single.duplicateCount, 2);
    });

    test('keeps a usable poster from any merged duplicate', () {
      const deduper = ResourceDeduper();

      final result = deduper.dedupe([
        _resource(
          id: 'a',
          title: '漫长的季节',
          year: '2023',
          fileSize: '35GB',
          shareUrl: 'https://www.aliyundrive.com/s/posterless123',
          source: 'source_a',
        ),
        _resource(
          id: 'b',
          title: '漫长的季节 4K',
          posterUrl: 'https://example.com/poster.jpg',
          shareUrl: 'https://www.alipan.com/s/posterless123',
          source: 'source_b',
        ),
      ]);

      expect(result, hasLength(1));
      expect(result.single.posterUrl, 'https://example.com/poster.jpg');
    });

    test('ranks stronger matches before noisy titles', () async {
      final aggregator = ResourceAggregator(
        sources: [
          _FakeSource(
            id: 'trusted',
            label: 'trusted',
            trustScore: 80,
            resources: [
              _resource(
                id: 'good',
                title: '繁花',
                year: '2023',
                shareUrl: 'https://www.alipan.com/s/good123',
                fileSize: '45GB',
                source: 'trusted',
              ),
              _resource(
                id: 'noisy',
                title: '繁花 在线观看 免费下载 阿里云盘',
                shareUrl: 'https://example.com/fanhua',
                source: 'trusted',
              ),
            ],
          ),
        ],
      );

      final result = await aggregator.search('繁花');

      expect(result.resources, hasLength(2));
      expect(result.resources.first.id, 'good');
      expect(
        result.resources.first.qualityScore,
        greaterThan(result.resources.last.qualityScore),
      );
    });

    test('retries sources with variant-normalized Chinese query', () async {
      final source = _QueryAwareFakeSource(
        id: 'source_a',
        label: 'source_a',
        trustScore: 70,
        resourcesByQuery: {
          '狂飙': [
            _resource(
              id: 'kuangbiao',
              title: '狂飙',
              year: '2023',
              shareUrl: 'https://www.alipan.com/s/kuangbiao123',
              source: 'source_a',
            ),
          ],
        },
      );
      final aggregator = ResourceAggregator(sources: [source]);

      final result = await aggregator.search('狂飚');

      expect(source.queries, ['狂飚', '狂飙']);
      expect(result.resources, hasLength(1));
      expect(result.resources.single.title, '狂飙');
    });

    test('filters placeholder share links from search results', () async {
      final aggregator = ResourceAggregator(
        sources: [
          _FakeSource(
            id: 'local',
            label: 'local',
            trustScore: 70,
            resources: [
              _resource(
                id: 'seed',
                title: '狂飙',
                shareUrl: 'https://www.aliyundrive.com/s/example5',
                source: 'local',
              ),
            ],
          ),
        ],
      );

      final result = await aggregator.search('狂飙');

      expect(result.totalBeforeDedupe, 1);
      expect(result.resources, isEmpty);
    });
  });

  group('ResourceService', () {
    test('detects configured remote data sources', () {
      final empty = ResourceService(sources: const []);
      final remote = ResourceService(
        remoteUrls: const ['https://api.example.test'],
        sources: [RemoteSearchSource(baseUrl: 'https://api.example.test')],
      );

      expect(empty.hasConfiguredDataSources, isFalse);
      expect(remote.hasConfiguredDataSources, isTrue);
    });

    test('uses alipansou adapter for configured remote url', () {
      final service = ResourceService(remoteUrls: const ['alipansou.com']);

      expect(service.sources.whereType<AlipansouSearchSource>(), hasLength(1));
    });

    test('remote source ids are prefixed so multiple adapters can coexist', () {
      expect(RemoteSearchSource().id, 'remote:generic');
      expect(AlipansouSearchSource().id, 'remote:alipansou');
    });

    test('exposes per-source status and failures', () async {
      final service = ResourceService(
        sources: [
          _FakeSource(
            id: 'local',
            label: '本地',
            trustScore: 70,
            resources: [
              _resource(
                id: 'local-a',
                title: '繁花',
                shareUrl: 'https://www.alipan.com/s/fanhua123',
                source: 'local',
              ),
            ],
          ),
          const _ThrowingSource(id: 'remote', label: '远程', trustScore: 50),
        ],
      );

      final result = await service.searchDetailed('繁花');

      expect(result.results, hasLength(1));
      expect(result.totalBeforeDedupe, 1);
      expect(result.sourceStatuses, hasLength(2));
      expect(
        result.sourceStatuses
            .firstWhere((status) => status.sourceId == 'local')
            .level,
        SourceStatusLevel.success,
      );
      expect(
        result.sourceStatuses
            .firstWhere((status) => status.sourceId == 'remote')
            .level,
        SourceStatusLevel.failure,
      );
    });

    test('queries backup remote urls in parallel and merges deduped results', () async {
      final local = _QueryAwareFakeSource(
        id: 'local',
        label: '本地',
        trustScore: 70,
        resourcesByQuery: const {},
      );
      const primaryRemote = _FakeSource(
        id: 'remote:generic:primary.test',
        label: '主远程',
        trustScore: 64,
        resources: [],
      );

      // 两个备用源都到达后才放行：串行执行会卡死超时，并行才能完成。
      final gate = Completer<void>();
      var startedCount = 0;
      void onStart() {
        startedCount++;
        if (startedCount == 2) gate.complete();
      }

      Future<void> waitForGate() =>
          gate.future.timeout(const Duration(seconds: 10));

      final backup1 = _GatedFakeSource(
        id: 'remote:generic:b1.test',
        label: '备用1',
        trustScore: 64,
        onStart: onStart,
        gate: waitForGate,
        resources: [
          _resource(
            id: 'b1a',
            title: '繁花',
            shareUrl: 'https://www.aliyundrive.com/s/shared123',
            source: 'remote:generic:b1.test',
          ),
        ],
      );
      final backup2 = _GatedFakeSource(
        id: 'remote:generic:b2.test',
        label: '备用2',
        trustScore: 64,
        onStart: onStart,
        gate: waitForGate,
        resources: [
          _resource(
            id: 'b2a',
            title: '繁花 阿里云盘',
            shareUrl: 'https://www.alipan.com/s/shared123',
            source: 'remote:generic:b2.test',
          ),
          _resource(
            id: 'b2b',
            title: '繁花 4K',
            shareUrl: 'https://pan.baidu.com/s/fanhua4k',
            source: 'remote:generic:b2.test',
          ),
        ],
      );

      final service = ResourceService(
        sources: [local, primaryRemote],
        remoteUrls: const [
          'https://primary.test',
          'https://b1.test',
          'https://b2.test',
        ],
        remoteSourceFactory: (url) =>
            url.contains('b1') ? backup1 : backup2,
      );

      final response = await service.searchDetailed('繁花');

      expect(startedCount, 2);
      // 同一分享在两个备用源去重合并，加上独立链接共 2 条。
      expect(response.total, 2);
      final merged = response.results.firstWhere(
        (resource) => resource.duplicateCount > 1,
      );
      expect(
        merged.mergedSources,
        containsAll(['remote:generic:b1.test', 'remote:generic:b2.test']),
      );
      // 本地源只在主聚合搜一次，fallback 不再重复搜索。
      expect(local.queries, ['繁花']);
      // 备用源状态按各自的 sources 列表映射，label 不再错位。
      final statusById = {
        for (final status in response.sourceStatuses) status.sourceId: status,
      };
      expect(statusById.keys, containsAll([
        'local',
        'remote:generic:primary.test',
        'remote:generic:b1.test',
        'remote:generic:b2.test',
      ]));
      expect(statusById['remote:generic:b1.test']!.sourceLabel, '备用1');
      expect(
        statusById['remote:generic:b1.test']!.level,
        SourceStatusLevel.success,
      );
      expect(
        statusById['remote:generic:b2.test']!.level,
        SourceStatusLevel.success,
      );
      expect(
        statusById['remote:generic:primary.test']!.level,
        SourceStatusLevel.empty,
      );
    });

    test('skips backup remote urls when primary results are sufficient', () async {
      var factoryCalled = false;
      final service = ResourceService(
        sources: [
          _FakeSource(
            id: 'local',
            label: '本地',
            trustScore: 70,
            resources: [
              _resource(
                id: 'a',
                title: '繁花',
                shareUrl: 'https://www.alipan.com/s/fanhua1',
                source: 'local',
              ),
              _resource(
                id: 'b',
                title: '繁花',
                shareUrl: 'https://www.alipan.com/s/fanhua2',
                source: 'local',
              ),
              _resource(
                id: 'c',
                title: '繁花',
                shareUrl: 'https://www.alipan.com/s/fanhua3',
                source: 'local',
              ),
            ],
          ),
        ],
        remoteUrls: const ['https://primary.test', 'https://b1.test'],
        remoteSourceFactory: (url) {
          factoryCalled = true;
          return const _FakeSource(
            id: 'remote:generic:b1.test',
            label: '备用1',
            trustScore: 64,
            resources: [],
          );
        },
      );

      final response = await service.searchDetailed('繁花');

      expect(factoryCalled, isFalse);
      expect(response.total, 3);
    });
  });

  group('RemoteSearchSource', () {
    Map<String, dynamic> pansouPayload() {
      return {
        'code': 0,
        'message': 'success',
        'data': {
          'total': 2,
          'merged_by_type': {
            'aliyun': [
              {
                'url': 'https://www.alipan.com/s/godfather123',
                'password': 'ab12',
                'note': '教父 The.Godfather.1972.1080p.BluRay 3.38GB',
                'datetime': '2024-12-26T00:00:00Z',
                'source': 'plugin:test',
              },
            ],
            'baidu': [
              {
                'url': 'https://pan.baidu.com/s/godfather2',
                'password': '',
                'note': '教父2 1974 13.37GB',
                'datetime': '2025-01-04T00:00:00Z',
                'source': 'tg:channel',
              },
            ],
          },
        },
      };
    }

    test('queries PanSou-compatible APIs with POST first', () async {
      final methods = <String>[];
      final dio = Dio(BaseOptions(baseUrl: 'https://pansou.example.test'))
        ..httpClientAdapter = _FakeHttpClientAdapter((options) {
          methods.add(options.method);
          if (options.method == 'POST' && options.path == '/api/search') {
            return ResponseBody.fromString(
              jsonEncode(pansouPayload()),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          return ResponseBody.fromString('Not Found', 404);
        });
      final source = RemoteSearchSource(
        baseUrl: 'https://pansou.example.test',
        dio: dio,
      );

      final result = await source.search('教父');

      expect(methods, ['POST']);
      expect(result.resources, hasLength(2));
      final aliyun = result.resources.first;
      expect(aliyun.shareUrl, 'https://www.alipan.com/s/godfather123');
      expect(aliyun.sharePwd, 'ab12');
      expect(aliyun.title, contains('教父'));
      expect(aliyun.source, 'remote:plugin:test');
      expect(aliyun.updatedAt, DateTime.utc(2024, 12, 26));
      expect(result.resources.last.shareUrl, 'https://pan.baidu.com/s/godfather2');
    });

    test('falls back to GET when POST is not supported', () async {
      final methods = <String>[];
      final dio = Dio(BaseOptions(baseUrl: 'https://legacy.example.test'))
        ..httpClientAdapter = _FakeHttpClientAdapter((options) {
          methods.add(options.method);
          if (options.method == 'POST') {
            return ResponseBody.fromString('Method Not Allowed', 405);
          }
          expect(options.queryParameters['kw'], '教父');
          return ResponseBody.fromString(
            jsonEncode(pansouPayload()),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });
      final source = RemoteSearchSource(
        baseUrl: 'https://legacy.example.test',
        dio: dio,
      );

      final result = await source.search('教父');

      expect(methods, ['POST', 'GET']);
      expect(result.resources, hasLength(2));
    });

    test('caches remote results within the TTL window', () async {
      var postCount = 0;
      final dio = Dio(BaseOptions(baseUrl: 'https://pansou.example.test'))
        ..httpClientAdapter = _FakeHttpClientAdapter((options) {
          postCount++;
          return ResponseBody.fromString(
            jsonEncode(pansouPayload()),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });
      final source = RemoteSearchSource(
        baseUrl: 'https://pansou.example.test',
        dio: dio,
      );

      final first = await source.search('繁花');
      final second = await source.search('繁花');
      final other = await source.search('狂飙');

      expect(postCount, 2);
      expect(first.resources, hasLength(2));
      expect(second.resources, hasLength(2));
      expect(other.resources, hasLength(2));
    });

    test('source id carries the host so remote adapters stay distinct', () {
      expect(RemoteSearchSource().id, 'remote:generic');
      expect(
        RemoteSearchSource(baseUrl: 'https://so.252035.xyz').id,
        'remote:generic:so.252035.xyz',
      );
      expect(
        RemoteSearchSource(baseUrl: 'pansou.example.com:8080').id,
        'remote:generic:pansou.example.com',
      );
    });
  });

  group('AlipansouSearchSource', () {
    test('supports alipansou host names', () {
      expect(AlipansouSearchSource.supports('https://alipansou.com'), isTrue);
      expect(
        AlipansouSearchSource.supports('https://www.alipansou.com'),
        isTrue,
      );
      expect(AlipansouSearchSource.supports('alipansou.com'), isTrue);
      expect(
        AlipansouSearchSource.supports('https://api.example.test'),
        isFalse,
      );
    });

    test('computes challenge cookie value used by alipansou', () {
      final cookie = AlipansouSearchSource.challengeCookieValue(
        '4592c1122aa2602528737b5ea1bbb7c665d6667c4493a502f907433bf8e5230b'
        'b07dc20337475005417a3429e2eaa34c',
      );

      expect(
        cookie,
        '6e7ceb2a708864a5fe98e470d4ede4a13b51e89dd15c55832d34b739291461d0'
        'ecb43190217dc7ca65a57a3f265ebf1248de754a46791617dbaf5a33004c7def'
        '28778c7a5356ced7e22474f6a6e16bd77e5ef8c83fa9a47022ac5cf3862f8a'
        '24503e3a3e3ba98027c359b121a95e1c88',
      );
    });

    test('parses search cards and resolves cv redirects', () async {
      const challenge =
          '4592c1122aa2602528737b5ea1bbb7c665d6667c4493a502f907433bf8e5230b'
          'b07dc20337475005417a3429e2eaa34c';
      final dio = Dio(BaseOptions(baseUrl: 'https://alipansou.com'))
        ..httpClientAdapter = _FakeHttpClientAdapter((options) {
          if (options.path == '/search' && options.headers['Cookie'] == null) {
            return ResponseBody.fromString(
              '''
              <html>
                <div id="ori" style="display:none;">/search?k=主角</div>
                <script>start_load("$challenge")</script>
                ck_ml_sea_
              </html>
              ''',
              200,
              headers: {
                Headers.contentTypeHeader: ['text/html; charset=utf-8'],
              },
            );
          }

          if (options.path == '/search' &&
              options.headers['Cookie']?.toString().contains('ck_ml_sea_=') ==
                  true) {
            return ResponseBody.fromString(
              '''
              <a href="/s/lfw80FXpCeBCoimtzj8exbPDsIri8" target="_blank">
                <van-card>
                  <template #title>
                    <div name="content-title">
                      <span style='color:red;'>主角</span>(2026） 4K 更新至13集
                    </div>
                  </template>
                  <template #bottom>
                    <div>
                      时间: 2026-05-10 &nbsp;&nbsp;格式: <b>文件夹</b> &nbsp;&nbsp;大小: 3.8G
                    </div>
                  </template>
                </van-card>
              </a>
              ''',
              200,
              headers: {
                Headers.contentTypeHeader: ['text/html; charset=utf-8'],
              },
            );
          }

          if (options.path == '/cv/lfw80FXpCeBCoimtzj8exbPDsIri8') {
            return ResponseBody.fromString(
              '<a href="https://www.alipan.com/s/MMBcWB9zCUf">Found</a>',
              302,
              headers: {
                'location': ['https://www.alipan.com/s/MMBcWB9zCUf'],
              },
            );
          }

          return ResponseBody.fromString('', 404);
        });
      final source = AlipansouSearchSource(dio: dio);

      final result = await source.search('主角');

      expect(result.resources, hasLength(1));
      final resource = result.resources.single;
      expect(resource.title, '主角 (2026） 4K 更新至13集');
      expect(resource.shareUrl, 'https://www.alipan.com/s/MMBcWB9zCUf');
      expect(resource.fileSize, '3.8GB');
      expect(resource.episodeCount, 13);
      expect(resource.updatedAt, DateTime(2026, 5, 10));
    });

    test('limits concurrent share link resolutions and isolates failures', () async {
      const cardCount = 30;
      const concurrencyLimit = 5;
      final html = StringBuffer();
      for (var i = 0; i < cardCount; i++) {
        html.writeln('''
          <a href="/s/token$i" target="_blank">
            <van-card>
              <template #title>
                <div name="content-title">主角 $i (2026) 更新至13集</div>
              </template>
              <template #bottom>
                <div>时间: 2026-05-10 &nbsp;&nbsp;格式: <b>文件夹</b> &nbsp;&nbsp;大小: 3.8G</div>
              </template>
            </van-card>
          </a>
        ''');
      }

      var inFlight = 0;
      var peak = 0;
      final dio = Dio(BaseOptions(baseUrl: 'https://alipansou.com'))
        ..httpClientAdapter = _FakeHttpClientAdapter((options) async {
          if (options.path == '/search') {
            return ResponseBody.fromString(
              html.toString(),
              200,
              headers: {
                Headers.contentTypeHeader: ['text/html; charset=utf-8'],
              },
            );
          }
          if (options.path.startsWith('/cv/')) {
            inFlight++;
            if (inFlight > peak) peak = inFlight;
            await Future<void>.delayed(const Duration(milliseconds: 5));
            inFlight--;
            if (options.path == '/cv/token7') {
              return ResponseBody.fromString('Server Error', 500);
            }
            final token = options.path.substring('/cv/'.length);
            return ResponseBody.fromString(
              '<a href="https://www.alipan.com/s/$token">Found</a>',
              302,
              headers: {
                'location': ['https://www.alipan.com/s/$token'],
              },
            );
          }
          return ResponseBody.fromString('', 404);
        });
      final source = AlipansouSearchSource(
        maxConcurrentResolutions: concurrencyLimit,
        dio: dio,
      );

      final result = await source.search('主角');

      expect(result.resources, hasLength(cardCount));
      expect(peak, lessThanOrEqualTo(concurrencyLimit));
      expect(peak, greaterThan(1));
      final failed = result.resources.firstWhere(
        (resource) => resource.title.contains('主角 7'),
      );
      expect(failed.shareUrl, 'https://alipansou.com/cv/token7');
    });
  });

  group('LocalLibraryService', () {
    test(
      'stores favorites, history, invalid reports, settings and validation cache',
      () async {
        final service = LocalLibraryService(enablePersistence: false);
        final resource = _resource(
          id: 'fav',
          title: '漫长的季节',
          shareUrl: 'https://www.alipan.com/s/season123',
          source: 'local',
        );
        final validated = resource.copyWith(
          validation: LinkValidationResult(
            level: LinkValidationLevel.recognizedShare,
            reason: '已识别',
            checkedAt: DateTime(2026),
          ),
        );

        expect(await service.toggleFavorite(resource), isTrue);
        await service.recordOpened(resource);
        await service.recordSearch('漫长的季节', 12);
        await service.reportInvalid(resource);
        await service.cacheValidation(validated);
        await service.updateSettings(
          const LibrarySettings(
            enableRemote: false,
            remoteUrls: ['https://example.com'],
            darkMode: false,
            telegramChannels: ['movie_channel'],
          ),
        );

        final snapshot = await service.snapshot();
        final cached = await service.applyCachedValidation([resource]);

        expect(snapshot.favorites.single.title, '漫长的季节');
        expect(snapshot.recentlyOpened.single.shareUrl, resource.shareUrl);
        expect(snapshot.searchHistory.single.query, '漫长的季节');
        expect(snapshot.invalidReports.single.shareUrl, resource.shareUrl);
        expect(snapshot.settings.enableRemote, isFalse);
        expect(snapshot.settings.darkMode, isFalse);
        expect(snapshot.settings.telegramChannels, ['movie_channel']);
        expect(
          cached.single.validation?.level,
          LinkValidationLevel.recognizedShare,
        );
      },
    );

    test(
      'uses canonical resource keys for favorites and validation cache',
      () async {
        final service = LocalLibraryService(enablePersistence: false);
        final aliyun = _resource(
          id: 'a',
          title: '狂飙',
          shareUrl: 'https://www.aliyundrive.com/s/same123?pwd=abcd',
          source: 'local',
        );
        final alipan = _resource(
          id: 'b',
          title: '狂飙 阿里云盘',
          shareUrl: 'https://www.alipan.com/s/same123',
          source: 'remote',
        );
        final validated = aliyun.copyWith(
          validation: LinkValidationResult(
            level: LinkValidationLevel.recognizedShare,
            reason: '已识别',
            checkedAt: DateTime(2026),
          ),
        );

        expect(await service.toggleFavorite(aliyun), isTrue);
        expect(await service.toggleFavorite(alipan), isFalse);
        await service.cacheValidation(validated);

        final snapshot = await service.snapshot();
        final cached = await service.applyCachedValidation([alipan]);

        expect(snapshot.favorites, isEmpty);
        expect(
          cached.single.validation?.level,
          LinkValidationLevel.recognizedShare,
        );
      },
    );

    test('imports and exports portable config packages', () async {
      final service = LocalLibraryService(enablePersistence: false);

      final imported = await service.importConfig('''
{
  "app": "jusou",
  "schema_version": 1,
  "settings": {
    "enable_remote": false,
    "remote_urls": [
      "https://one.example.test",
      "https://two.example.test",
      "https://one.example.test"
    ],
    "dark_mode": false,
    "telegram_channels": [
      "@MovieShare",
      "https://t.me/s/DramaShare",
      "bad channel"
    ]
  }
}
''');

      expect(imported.enableRemote, isFalse);
      expect(imported.remoteUrls, [
        'https://one.example.test',
        'https://two.example.test',
      ]);
      expect(imported.darkMode, isFalse);
      expect(imported.telegramChannels, ['movieshare', 'dramashare']);

      final exported = await service.exportConfig(exportedAt: DateTime(2026));

      expect(exported, contains('"app": "jusou"'));
      expect(exported, contains('"schema_version": 1'));
      expect(exported, contains('"enable_remote": false'));
      expect(exported, contains('"telegram_channels": ['));
      expect(exported, contains('"movieshare"'));
    });

    test(
      'writes selected config files by overwriting existing content',
      () async {
        final dir = await Directory.systemTemp.createTemp('jusou_config_test');
        addTearDown(() => dir.delete(recursive: true));
        final path = p.join(dir.path, 'config.json');
        await File(path).writeAsString('old content');

        final service = LocalLibraryService(enablePersistence: false);
        await service.updateSettings(
          const LibrarySettings(
            enableRemote: false,
            remoteUrls: ['https://overwrite.example.test'],
            darkMode: false,
            telegramChannels: ['overwrite_channel'],
          ),
        );

        await service.writeConfigFileAt(path);
        final content = await File(path).readAsString();
        expect(content, isNot('old content'));

        final imported = await LocalLibraryService(
          enablePersistence: false,
        ).importConfigFile(path);
        expect(imported.remoteUrls, ['https://overwrite.example.test']);
        expect(imported.telegramChannels, ['overwrite_channel']);
      },
    );
  });

  group('ResourceFilterService', () {
    const service = ResourceFilterService();

    test('filters by type', () {
      final resources = [
        _resource(
          id: 'm1',
          title: '电影A',
          shareUrl: 'https://www.alipan.com/s/m1',
          source: 'local',
        ),
        _resource(
          id: 't1',
          title: '剧集B',
          shareUrl: 'https://www.alipan.com/s/t1',
          source: 'local',
          year: '2023',
        ),
      ];
      // 修改 type，默认都是 'movie'
      final tvResource = resources[1].copyWith(type: 'tv');
      final allResources = [resources[0], tvResource];

      final movies = service.apply(
        allResources,
        const FilterCriteria(typeFilter: TypeFilter.movie),
      );
      final tvs = service.apply(
        allResources,
        const FilterCriteria(typeFilter: TypeFilter.tv),
      );

      expect(movies, hasLength(1));
      expect(movies.single.title, '电影A');
      expect(tvs, hasLength(1));
      expect(tvs.single.title, '剧集B');
    });

    test('filters by provider and year', () {
      final resources = [
        _resource(
          id: 'a1',
          title: '阿里资源',
          shareUrl: 'https://www.alipan.com/s/a1',
          source: 'local',
          year: '2023',
        ),
        _resource(
          id: 'b1',
          title: '百度资源',
          shareUrl: 'https://pan.baidu.com/s/b1',
          source: 'local',
          year: '2024',
        ),
      ];

      final aliyun2023 = service.apply(
        resources,
        const FilterCriteria(provider: 'aliyun', year: '2023'),
      );
      expect(aliyun2023, hasLength(1));
      expect(aliyun2023.single.title, '阿里资源');

      final baiduAll = service.apply(
        resources,
        const FilterCriteria(provider: 'baidu'),
      );
      expect(baiduAll, hasLength(1));
      expect(baiduAll.single.title, '百度资源');
    });

    test('filters by share code presence', () {
      final resources = [
        _resource(
          id: 'c1',
          title: '无码',
          shareUrl: 'https://www.alipan.com/s/c1',
          source: 'local',
        ),
        _resource(
          id: 'c2',
          title: '有码',
          shareUrl: 'https://www.alipan.com/s/c2',
          source: 'local',
          year: '2023',
        ).copyWith(sharePwd: '1234'),
      ];

      final withCode = service.apply(
        resources,
        const FilterCriteria(codeFilter: CodeFilter.withCode),
      );
      final withoutCode = service.apply(
        resources,
        const FilterCriteria(codeFilter: CodeFilter.withoutCode),
      );

      expect(withCode, hasLength(1));
      expect(withCode.single.title, '有码');
      expect(withoutCode, hasLength(1));
      expect(withoutCode.single.title, '无码');
    });

    test('filters by validation status', () {
      final resources = [
        _resource(
          id: 'v1',
          title: '已校验',
          shareUrl: 'https://www.alipan.com/s/v1',
          source: 'local',
        ).copyWith(
          validation: LinkValidationResult(
            level: LinkValidationLevel.recognizedShare,
            reason: '已识别',
            checkedAt: DateTime(2026),
          ),
        ),
        _resource(
          id: 'v2',
          title: '失效',
          shareUrl: 'https://www.alipan.com/s/v2',
          source: 'local',
        ).copyWith(
          validation: LinkValidationResult(
            level: LinkValidationLevel.invalid,
            reason: 'test',
            checkedAt: DateTime(2026),
          ),
        ),
      ];

      final validOnly = service.apply(
        resources,
        const FilterCriteria(validationFilter: ValidationFilter.verified),
      );
      final invalidOnly = service.apply(
        resources,
        const FilterCriteria(validationFilter: ValidationFilter.invalid),
      );

      expect(validOnly, hasLength(1));
      expect(validOnly.single.title, '已校验');
      expect(invalidOnly, hasLength(1));
      expect(invalidOnly.single.title, '失效');
    });

    test('filters merged sources only', () {
      final resources = [
        _resource(
          id: 's1',
          title: '单源',
          shareUrl: 'https://www.alipan.com/s/s1',
          source: 'local',
        ),
        _resource(
          id: 's2',
          title: '多源',
          shareUrl: 'https://www.alipan.com/s/s2',
          source: 'local',
        ).copyWith(duplicateCount: 3),
      ];

      final mergedOnly = service.apply(
        resources,
        const FilterCriteria(onlyMergedSources: true),
      );
      expect(mergedOnly, hasLength(1));
      expect(mergedOnly.single.title, '多源');
    });

    test('sorts by latest and file size', () {
      final resources = [
        _resource(
          id: 'old',
          title: '旧资源',
          shareUrl: 'https://www.alipan.com/s/old',
          source: 'local',
          fileSize: '1GB',
        ),
        _resource(
          id: 'new',
          title: '新资源',
          shareUrl: 'https://www.alipan.com/s/new',
          source: 'local',
          fileSize: '10GB',
        ),
      ];
      final withDates = [
        resources[0].copyWith(updatedAt: DateTime(2024)),
        resources[1].copyWith(updatedAt: DateTime(2026)),
      ];

      final byLatest = service.apply(
        withDates,
        const FilterCriteria(sortMode: SortMode.latest),
      );
      expect(byLatest.first.title, '新资源');

      final bySize = service.apply(
        withDates,
        const FilterCriteria(sortMode: SortMode.fileSize),
      );
      expect(bySize.first.title, '新资源');
    });

    test('sorts by multi-source trust', () {
      final resources = [
        _resource(
          id: 'single',
          title: '单源',
          shareUrl: 'https://www.alipan.com/s/single',
          source: 'local',
        ),
        _resource(
          id: 'multi',
          title: '多源',
          shareUrl: 'https://www.alipan.com/s/multi',
          source: 'local',
        ).copyWith(duplicateCount: 5, qualityScore: 80),
      ];

      final byMultiSource = service.apply(
        resources,
        const FilterCriteria(sortMode: SortMode.multiSource),
      );
      expect(byMultiSource.first.title, '多源');
      expect(byMultiSource.last.title, '单源');
    });
  });
}

class _FakeHttpClientAdapter implements HttpClientAdapter {
  final FutureOr<ResponseBody> Function(RequestOptions options) handler;

  const _FakeHttpClientAdapter(this.handler);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

class _FakeSource implements ResourceSource {
  @override
  final String id;

  @override
  final String label;

  @override
  final int trustScore;

  final List<Resource> resources;

  const _FakeSource({
    required this.id,
    required this.label,
    required this.trustScore,
    required this.resources,
  });

  @override
  Future<SourceSearchResult> search(String query) async {
    return SourceSearchResult(
      sourceId: id,
      sourceLabel: label,
      resources: resources,
      total: resources.length,
      elapsedMs: 0,
    );
  }
}

class _QueryAwareFakeSource implements ResourceSource {
  @override
  final String id;

  @override
  final String label;

  @override
  final int trustScore;

  final Map<String, List<Resource>> resourcesByQuery;
  final List<String> queries = [];

  _QueryAwareFakeSource({
    required this.id,
    required this.label,
    required this.trustScore,
    required this.resourcesByQuery,
  });

  @override
  Future<SourceSearchResult> search(String query) async {
    queries.add(query);
    final resources = resourcesByQuery[query] ?? const <Resource>[];
    return SourceSearchResult(
      sourceId: id,
      sourceLabel: label,
      resources: resources,
      total: resources.length,
      elapsedMs: 0,
    );
  }
}

class _GatedFakeSource implements ResourceSource {
  @override
  final String id;

  @override
  final String label;

  @override
  final int trustScore;

  final List<Resource> resources;
  final void Function() onStart;
  final Future<void> Function() gate;

  const _GatedFakeSource({
    required this.id,
    required this.label,
    required this.trustScore,
    required this.resources,
    required this.onStart,
    required this.gate,
  });

  @override
  Future<SourceSearchResult> search(String query) async {
    onStart();
    await gate();
    return SourceSearchResult(
      sourceId: id,
      sourceLabel: label,
      resources: resources,
      total: resources.length,
      elapsedMs: 0,
    );
  }
}

class _ThrowingSource implements ResourceSource {
  @override
  final String id;

  @override
  final String label;

  @override
  final int trustScore;

  const _ThrowingSource({
    required this.id,
    required this.label,
    required this.trustScore,
  });

  @override
  Future<SourceSearchResult> search(String query) async {
    throw StateError('boom');
  }
}

Resource _resource({
  required String id,
  required String title,
  required String shareUrl,
  required String source,
  String? year,
  String? fileSize,
  String? posterUrl,
}) {
  return Resource(
    id: id,
    title: title,
    year: year,
    type: 'movie',
    shareUrl: shareUrl,
    posterUrl: posterUrl,
    fileSize: fileSize,
    source: source,
    updatedAt: DateTime(2026),
  );
}
