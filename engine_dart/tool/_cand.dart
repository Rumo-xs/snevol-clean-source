import 'dart:io';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
void main() {
  Paths.homeOverride = Directory('../.runtime/probe-3').absolute.path;
  final reg = Registry(dirs: [...Paths.userProviderDirs.reversed], keyDir: Paths.keyDir, env: Platform.environment)..reload();
  final c = reg.candidates(caps: const ['chat', 'tools']);
  for (final ch in ['qodercn', 'trae', 'aggregate', 'jet-hub-auto']) {
    final hit = c.where((e) => e.$2.id.startsWith('$ch/')).toList();
    if (hit.isEmpty) {
      stdout.writeln('$ch: 不在候选里');
    } else {
      stdout.writeln('$ch: ${hit.length} 个，首个 ${hit.first.$2.id} caps=${hit.first.$2.caps}');
    }
  }
}
