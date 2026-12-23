import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';

import 'package:jusou/core/theme.dart';
import 'package:jusou/data/models/resource.dart';
import 'package:jusou/data/services/local_library_service.dart';
import 'package:jusou/data/services/resource_service.dart';
import 'package:jusou/data/services/resource_source.dart';
import 'package:jusou/main.dart';
import 'package:jusou/presentation/pages/home_page.dart';

void main() {
  testWidgets('Jusou app shows search field', (WidgetTester tester) async {
    await tester.pumpWidget(const JusouApp());

    expect(find.text('搜电影、电视剧...'), findsOneWidget);
    expect(find.text('搜索多来源网盘资源'), findsOneWidget);
    expect(find.byIcon(Icons.tune), findsOneWidget);
    expect(find.byIcon(Icons.more_vert), findsNothing);
  });

  testWidgets('Jusou settings exposes config import and export actions', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const JusouApp());

    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();

    expect(find.text('导出配置'), findsOneWidget);
    expect(find.text('导入配置'), findsOneWidget);
  });

  testWidgets('Search field accepts text input', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const JusouApp());

    final searchField = find.byType(TextField);
    expect(searchField, findsOneWidget);

    await tester.enterText(searchField, '流浪地球');
    await tester.pump();

    expect(find.text('流浪地球'), findsOneWidget);
  });

  testWidgets('Settings sheet shows expected controls', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const JusouApp());

    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();

    // 设置面板应显示关键配置项
    expect(find.text('远程搜索'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('导出配置'), findsOneWidget);
    expect(find.text('导入配置'), findsOneWidget);
  });

  testWidgets('Empty state shows discovery categories', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const JusouApp());

    expect(find.text('电影'), findsOneWidget);
    expect(find.text('电视剧'), findsOneWidget);
    expect(find.text('纪录片'), findsOneWidget);
    expect(find.text('综艺'), findsOneWidget);
  });

  testWidgets('Clear button resets search results and returns to discovery', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: HomePage(
          libraryService: LocalLibraryService(enablePersistence: false),
          resourceService: ResourceService(
            sources: [
              _StaticSource(
                resources: [
                  Resource(
                    id: 'r1',
                    title: '繁花',
                    type: 'tv',
                    shareUrl: 'https://www.alipan.com/s/fanhua123',
                    source: 'local',
                    updatedAt: DateTime(2026),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    final searchField = find.byType(TextField);
    await tester.enterText(searchField, '繁花');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    // 推进 300ms 防抖计时器，触发真实搜索。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    // 搜索结果页：资源卡片可见，不再是发现页。
    expect(find.text('繁花'), findsWidgets);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();

    // 回到初始状态：发现页（含搜索历史）可见，输入框已清空。
    expect(find.text('搜索多来源网盘资源'), findsOneWidget);
    expect(find.text('搜索历史'), findsOneWidget);
    expect(
      tester.widget<TextField>(searchField).controller?.text,
      isEmpty,
    );
  });
}

class _StaticSource implements ResourceSource {
  final List<Resource> resources;

  const _StaticSource({required this.resources});

  @override
  String get id => 'test_static';

  @override
  String get label => '测试源';

  @override
  int get trustScore => 70;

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
