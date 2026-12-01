/// 文档格式层的往返验证。
///
///   dart run bin/doc_xml_check.dart
///
/// 三个方向都要对，缺一个换格式就是断链：
///   md → xml  （迁移旧书）
///   xml → plain（TTS / agent / 搜索，不能断）
///   xml → md  （导出 / 回退）
library;

import 'dart:io';

import '../lib/src/doc_xml.dart';

void check(String name, bool ok, String got) {
  stdout.writeln('${ok ? "OK  " : "FAIL"} $name${ok ? '' : '  → $got'}');
  if (!ok) exitCode = 1;
}

const sample = '''
风雪里的宫城。她没回头。

**这一句是加粗**，_这一句是斜体_，普通一句。

![风雪|w=80|align=right](images/img002.png)

收尾一段，带 <尖括号> 和 & 符号。
''';

void main() {
  final xml = mdToXml(sample);

  check('生成 XML 头', xml.startsWith('<?xml version="1.0"'), xml.split('\n').first);
  // 图片是 <img/>，不占 <p>；样本里 3 个文字段落
  check('文字段落 3 个', RegExp(r'<p>').allMatches(xml).length == 3,
      '${RegExp(r'<p>').allMatches(xml).length}');
  check('图片 1 个', RegExp(r'<img ').allMatches(xml).length == 1, xml);
  check('加粗转成 <b>', xml.contains('<b>这一句是加粗</b>'), xml);
  check('斜体转成 <i>', xml.contains('<i>这一句是斜体</i>'), xml);
  check(
      '图片带属性',
      xml.contains('<img src="images/img002.png" w="80" align="right" caption="风雪"/>'),
      xml);
  check('尖括号被转义', xml.contains('&lt;尖括号&gt;'), xml);
  check('& 被转义', xml.contains('&amp;'), xml);

  final plain = xmlToPlain(xml);
  // 原文本来就有 <尖括号>，所以不能粗暴断言"不含 <"——只断言标签被剥掉
  check('纯文本无标签',
      !plain.contains('<p>') && !plain.contains('</b>') && !plain.contains('<img'),
      plain);
  check('纯文本保留原文', plain.contains('风雪里的宫城。她没回头。'), plain);
  check('纯文本保留加粗文字', plain.contains('这一句是加粗'), plain);
  check('图片投影成人话', plain.contains('[插图：风雪]'), plain);
  check('纯文本还原实体', plain.contains('<尖括号>') && plain.contains('& 符号'), plain);

  final md = xmlToMd(xml);
  check('回 md 保留加粗', md.contains('**这一句是加粗**'), md);
  check('回 md 保留斜体', md.contains('_这一句是斜体_'), md);
  check('回 md 保留图片参数', md.contains('![风雪|w=80|align=right](images/img002.png)'), md);

  // 幂等：md → xml → md → xml 应当与第一次的 xml 完全相同
  final xml2 = mdToXml(md);
  check('往返幂等', xml2 == xml, '二次生成不一致');

  // 旧数据兜底：无标记的纯文本
  final bare = mdToXml('只有一段普通文字。');
  check('纯文本也能转', xmlToPlain(bare) == '只有一段普通文字。', xmlToPlain(bare));

  check('looksLikeDocXml 认得出', looksLikeDocXml(xml) && !looksLikeDocXml('普通文本'), '');
  check('图片行识别', isImageBlock('![a](images/x.png)') && !isImageBlock('正文里提到 ![a](x) 不算'),
      '');

  // 真实书库里踩到的：`李*文` 这种打码的裸星号不能被当成斜体
  final nick = mdToXml('请10号李*文到2号诊室就诊。');
  check('裸星号原样保留', xmlToPlain(nick) == '请10号李*文到2号诊室就诊。', xmlToPlain(nick));
  check('裸星号不生成 <i>', !nick.contains('<i>'), nick);
  final both = mdToXml('她说_别动_，然后走了。');
  check('下划线斜体生效', both.contains('<i>别动</i>'), both);
  final star = mdToXml('她说*别动*，然后走了。');
  check('星号不再当斜体', !star.contains('<i>'), star);
}
