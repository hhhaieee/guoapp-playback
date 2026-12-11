import 'package:duanju_app/ui/find/find_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  List<String> labels({required bool historyTab, required bool adultLocked}) =>
      findTabs(
        historyTab: historyTab,
        adultLocked: adultLocked,
      ).map((t) => t.label).toList();

  test('解锁且显示历史：历史、追剧、限制级历史、限制级追剧', () {
    expect(labels(historyTab: true, adultLocked: false), [
      '历史',
      '追剧',
      '限制级历史',
      '限制级追剧',
    ]);
  });

  test('隐藏片源锁打开：限制级历史与限制级追剧隐藏', () {
    expect(labels(historyTab: true, adultLocked: true), ['历史', '追剧']);
  });

  test('未解锁但关闭历史标签：仅追剧与限制级追剧', () {
    expect(labels(historyTab: false, adultLocked: false), ['追剧', '限制级追剧']);
  });

  test('锁打开且关闭历史标签：仅追剧', () {
    expect(labels(historyTab: false, adultLocked: true), ['追剧']);
  });

  test('限制级标签的 adult/history 标志正确，且「限制级」前缀可分离', () {
    final tabs = findTabs(historyTab: true, adultLocked: false);
    expect(tabs.map((t) => t.adult), [false, false, true, true]);
    expect(tabs.map((t) => t.history), [true, false, true, false]);
    for (final tab in tabs.where((t) => t.adult)) {
      expect(tab.label.startsWith('限制级'), isTrue);
      expect(tab.label.substring(3), anyOf('历史', '追剧'));
    }
  });
}
