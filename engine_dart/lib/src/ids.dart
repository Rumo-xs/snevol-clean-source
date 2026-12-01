/// id / 目录名规则 —— 对应 Python `project/store.py` 里的 `slugify` / `valid_pid` /
/// `next_id`。这三条是**数据兼容面**：两个实现必须给出完全一样的结果，
/// 否则同一本书在 Python 版和 Dart 版里会落到不同目录。
library;

/// Windows 文件系统不认的字符（与 Python 的正则逐字符一致）。
final RegExp _badChars = RegExp(r'[<>:"/\\|?*\x00-\x1f]');

/// Windows 保留设备名：即便带扩展名也不能当目录名用。
final Set<String> _reserved = {
  'CON', 'PRN', 'AUX', 'NUL',
  for (var i = 1; i <= 9; i++) 'COM$i',
  for (var i = 1; i <= 9; i++) 'LPT$i',
};

/// 书名 → 目录名。保留中文与空格，只去掉文件系统不认的字符。
String slugify(String text) {
  var name = text.trim().replaceAll(_badChars, '');
  name = name.replaceAll(RegExp(r'\s+'), ' ').trim();
  name = _trimDotsAndSpaces(name);
  if (name.length > 60) name = _trimDotsAndSpaces(name.substring(0, 60));
  return name.isEmpty ? '未命名' : name;
}

/// 去掉首尾的空格与点（`.gitignore` 那种尾点目录在 Windows 上建不出来）。
String _trimDotsAndSpaces(String s) {
  var start = 0;
  var end = s.length;
  while (start < end && (s[start] == ' ' || s[start] == '.')) {
    start++;
  }
  while (end > start && (s[end - 1] == ' ' || s[end - 1] == '.')) {
    end--;
  }
  return s.substring(start, end);
}

/// 目录名能不能当 pid 用。
bool validPid(String pid) {
  if (pid.isEmpty || pid.length > 80) return false;
  if (pid == '.' || pid == '..') return false;
  if (pid != pid.trim()) return false;
  if (pid.endsWith('.')) return false;
  if (_badChars.hasMatch(pid)) return false;
  return !_reserved.contains(pid.toUpperCase());
}

/// 在已有 id 里挑下一个可用编号。
///
/// Python 侧吃过亏：原来用 `len(items) + 1` 拼 id，删过一条就撞号，
/// 撞上之后按 id 查到的永远是先建的那条（「改了角色卡没反应」）。
String nextId(Iterable<String> existing, String prefix, {int width = 0}) {
  final used = existing.where((x) => x.startsWith(prefix)).toSet();
  var n = 1;
  while (true) {
    final num = width > 0 ? n.toString().padLeft(width, '0') : '$n';
    final cand = '$prefix$num';
    if (!used.contains(cand)) return cand;
    n++;
  }
}
