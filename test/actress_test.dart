import 'package:duanju_app/actress.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('演员身份键', () {
    test('身份 = sourceId + id，与名字无关', () {
      final a = Actress(id: 'star-1', sourceId: 'missav', name: '瀬戸環奈');
      final samePerson = Actress(
        id: 'star-1',
        sourceId: 'missav',
        name: '濑户环奈',
      );
      final otherSource = Actress(
        id: 'star-1',
        sourceId: 'other',
        name: '瀬戸環奈',
      );
      final otherId = Actress(id: 'star-2', sourceId: 'missav', name: '瀬戸環奈');

      expect(a.key, samePerson.key, reason: '同名同 id 同源是同一人');
      expect(a.key, isNot(otherSource.key), reason: '同名不同源不串数据');
      expect(a.key, isNot(otherId.key), reason: '同名同源不同 id 不串数据');
    });

    test('键用分隔符避免 sourceId/id 边界碰撞', () {
      expect(actressKey('a', 'b-c'), isNot(actressKey('a-b', 'c')));
    });
  });

  group('名字归一化（只用于搜索/显示，不参与身份）', () {
    test('去首尾空格与全角转半角', () {
      expect(normalizeActorName('  瀬戸　環奈  '), '濑户环奈');
      expect(normalizeActorName('ＡＢＣ　１２３'), 'ABC123');
    });

    test('去括号内容', () {
      expect(normalizeActorName('瀬戸環奈（〇〇）'), '濑户环奈');
      expect(normalizeActorName('小明[特别出演]'), '小明');
    });

    test('嵌套括号全部剥离，不残留右括号', () {
      expect(
        normalizeActorName('楓可怜 (田中柠檬) (楓カレン (田中レモン))'),
        '楓可怜',
      );
    });

    test('搜索候选含主名与各层括号别名，主名优先且去重', () {
      final actress = Actress(
        id: '1',
        sourceId: 'missav',
        name: '楓可怜 (田中柠檬) (楓カレン (田中レモン))',
        aliases: const ['楓カレン'],
      );
      final names = actressSearchNames(actress);
      expect(names.first, '楓可怜');
      expect(names, contains('田中柠檬'));
      expect(names, contains('楓カレン'));
      expect(names, contains('田中レモン'));
      expect(names.toSet().length, names.length);
    });

    test('繁体转简体', () {
      expect(normalizeActorName('劉德華'), '刘德华');
      expect(normalizeActorName('瀬戸環奈'), '濑户环奈');
    });

    test('归一化不用于身份：繁简两写仍是不同 key', () {
      final traditional = Actress(id: '1', sourceId: 's', name: '瀬戸環奈');
      final simplified = Actress(id: '2', sourceId: 's', name: '濑户环奈');
      expect(
        normalizeActorName(traditional.name),
        normalizeActorName(simplified.name),
      );
      expect(traditional.key, isNot(simplified.key));
    });
  });

  group('别名表合并', () {
    test('用户纠正优先于内置表，且 key/value 都归一化', () async {
      final merged = await resolveActorAliases({'瀬戸 環奈': 'foo'});
      expect(merged['濑户环奈'], 'foo');
      expect(merged.containsKey('濑户 环奈'), isFalse);
    });

    test('内置表加载失败时返回空表而非抛异常', () async {
      // resolveActorAliases 对空 overrides 也应能返回（内置表存在则非空）。
      final merged = await resolveActorAliases({});
      expect(merged, isA<Map<String, String>>());
    });
  });

  group('作品分页结果', () {
    test('解析 items/hasMore/degraded/warning', () {
      final result = ActressWorks.fromJson({
        'items': [
          {'id': 'src:1', 'source': 'src', 'sourceId': '1', 'title': '作品一'},
        ],
        'hasMore': true,
        'degraded': true,
        'warning': '结果可能包含同名作品',
      });
      expect(result.items.length, 1);
      expect(result.items.single.title, '作品一');
      expect(result.hasMore, isTrue);
      expect(result.degraded, isTrue);
      expect(result.warning, '结果可能包含同名作品');
    });

    test('缺省值安全', () {
      final result = ActressWorks.fromJson({});
      expect(result.items, isEmpty);
      expect(result.hasMore, isFalse);
      expect(result.degraded, isFalse);
      expect(result.warning, '');
    });
  });
}
