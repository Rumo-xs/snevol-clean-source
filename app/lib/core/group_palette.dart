import 'package:flutter/material.dart';

import 'theme.dart';

/// 知识库分组的配色。
///
/// 取色规则：**按组在名单里的位置**，不是按组名 hash。
/// 理由：hash 会让两个相邻的组撞成同一个颜色（用户正是在靠颜色区分它们），
/// 而按位置取色能保证相邻组必然不同；组名改了颜色也不会跳，因为位置没变。
/// 代价是"删掉中间一个组，后面的组整体换色"—— 比撞色好接受。
const List<Color> kGroupPalette = [
  Color(0xFF6FA8FF), // 蓝
  Color(0xFFF5A65B), // 橙
  Color(0xFF5FC98A), // 绿
  Color(0xFFE27FB8), // 粉
  Color(0xFF9E8CFF), // 紫
  Color(0xFF4FC3D9), // 青
  Color(0xFFD9B44A), // 金
  Color(0xFFE0736B), // 红
  Color(0xFF8FBF6A), // 橄榄
  Color(0xFFB98CFF), // 淡紫
];

/// 组名 → 颜色。左栏组头、左栏条目、右栏详情都用这一个函数，三者才会一致。
/// 空组名（未分组）给中性灰，不参与配色轮转。
Color groupColor(String group, List<String> groups) {
  if (group.isEmpty) return T.textFaint;
  final i = groups.indexOf(group);
  if (i < 0) return kGroupPalette.first;
  return kGroupPalette[i % kGroupPalette.length];
}

/// 组色的一层很淡的底（16% 不透明度）。用在组头背景与右栏顶部条上，
/// 让"同组"这件事在余光里也能认出来，而不只是靠一根线。
Color groupTint(Color c) => c.withValues(alpha: 0.16);
