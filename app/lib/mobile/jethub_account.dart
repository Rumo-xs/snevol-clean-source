import '../core/agent_debug.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:snevol_engine/snevol_engine.dart' show Paths, joinPath;

import '../core/app_state.dart';
import '../core/local_engine.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import 'm_ui.dart';

/// JetHub 账号（纯 Dart 网关）。
///
/// **手机可以直接登录**，不需要先在 PC 上登。
/// 引擎那边本来就有 `account/create`（换登录地址）+ `login/poll`（轮询拿凭证），
/// 前后端的缺口只是"手机没法打开浏览器" —— 现在走 `snevol/platform` 的 `openUrl`。
///
/// 粘贴凭证只作为兜底：万一浏览器回不来（比如授权页被拦截），还能从桌面端复制。
class JethubAccountCard extends StatefulWidget {
  const JethubAccountCard({super.key, required this.state});

  /// 登录要走主引擎的 `/v1/jethub/*`，所以需要一份 AppState。
  final AppState state;

  @override
  State<JethubAccountCard> createState() => _JethubAccountCardState();
}

class _JethubAccountCardState extends State<JethubAccountCard> {
  String _status = '未检查';
  bool _ok = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _check();
  }

  File get _file => File(joinPath([Paths.home, 'jethub', 'credentials.yaml']));

  Future<void> _check() async {
    setState(() => _busy = true);
    try {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
      final req = await c.getUrl(Uri.parse('http://127.0.0.1:8472/health'));
      final resp = await req.close();
      final text = await utf8.decoder.bind(resp).join();
      c.close(force: true);
      final j = jsonDecode(text);
      if (!mounted) return;
      setState(() {
        _ok = j is Map && j['ok'] == true;
        _status = _ok
            ? '已就绪 · ${(j as Map)['account'] ?? ''}'
            : '网关在跑，但没有可用账号';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _ok = false;
        _status = '网关未响应：$e';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return MCard(
      onTap: _busy ? null : () => _open(context),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('JetHub 账号（Dart 网关）',
                    style: ui(16, weight: FontWeight.w600)),
                const SizedBox(height: 3),
                Text(_status,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: ui(13, color: _ok ? T.green : T.textFaint)),
              ],
            ),
          ),
          IconButton(
            tooltip: '重新检查',
            icon: const Icon(Icons.refresh, size: 18, color: T.textFaint),
            onPressed: _busy ? null : _check,
          ),
          const Icon(Icons.chevron_right, size: 18, color: T.textFaint),
        ],
      ),
    );
  }

  /// 点卡片先问一句「怎么登」：浏览器是主路径，粘贴是兜底。
  Future<void> _open(BuildContext context) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: T.surfaceAlt,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.language, color: T.accent),
              title: Text('用浏览器登录', style: ui(15)),
              subtitle: Text('在系统浏览器里授权，登录完自动回来',
                  style: mCaption()),
              onTap: () => Navigator.pop(ctx, 'browser'),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste, color: T.textDim),
              title: Text('粘贴凭证', style: ui(15)),
              subtitle:
                  Text('从桌面端复制 credentials.yaml 里的那一行', style: mCaption()),
              onTap: () => Navigator.pop(ctx, 'paste'),
            ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'browser') await _login();
    if (action == 'paste') await _import();
  }

  /// 浏览器登录：换地址 → 拉起系统浏览器 → 每 2 秒问一次，直到凭证落盘。
  ///
  /// 轮询上限 5 分钟，和引擎那边的会话 TTL 对齐 —— 引擎过期了再轮也没意义。
  Future<void> _login() async {
    setState(() => _busy = true);
    try {
      final start = await widget.state.client.jethubLoginStart('buddy');
      final url = '${start['login_url'] ?? ''}';
      final accountId = '${start['account_id'] ?? ''}';
      if (url.isEmpty || accountId.isEmpty) {
        throw StateError('引擎没给出登录地址：${start['note'] ?? start}');
      }
      final opened = await openExternalUrl(url);
      if (!opened) {
        throw StateError('没能打开浏览器。可以复制这个地址手动打开：\n$url');
      }
      if (!mounted) return;
      setState(() => _status = '已打开浏览器，请在那边完成授权…');

      for (var i = 0; i < 150; i++) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!mounted) return;
        final r = await widget.state.client.jethubLoginPoll('buddy', accountId);
        if (r.done) {
          await _check();
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('登录成功，账号已保存', style: ui(14))));
          return;
        }
        if (r.note.isNotEmpty) setState(() => _status = r.note);
      }
      if (!mounted) return;
      setState(() => _status = '登录超时，请重新点一次');
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = '登录失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final ctl = TextEditingController();
    if (_file.existsSync()) {
      try {
        final raw = _file.readAsStringSync();
        for (final line in raw.split('\n')) {
          if (line.startsWith('  BUDDY_ACCOUNT')) {
            final i = line.indexOf(':');
            if (i > 0) ctl.text = line.substring(i + 1).trim();
          }
        }
      } catch (e) {
        agentTrace('warn', '_import 失败：$e');
        // 读不出来就让用户重新粘
      }
    }
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('粘贴 JetHub 账号', style: mSubtitle()),
        content: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '桌面端打开 jethub/data/config/key/credentials.yaml，'
                '复制 BUDDY_ACCOUNT_… 后面那段 JSON（从 { 到 }）贴进来。\n'
                '只存在本机，不上传。',
                style: mCaption(),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: ctl,
                maxLines: 6,
                style: ui(12.5),
                decoration: InputDecoration(
                  hintText: '{"access_token":"…","refresh_token":"…"}',
                  hintStyle: ui(12.5, color: T.textFaint),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('取消', style: ui(15, color: T.textDim)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('保存', style: ui(15, color: T.accent)),
          ),
        ],
      ),
    );
    if (saved != true) return;

    var raw = ctl.text.trim();
    if (raw.startsWith("'")) raw = raw.substring(1);
    if (raw.endsWith("'")) raw = raw.substring(0, raw.length - 1);
    final Map<String, Object?>? j = _tryJson(raw);
    if (j == null || '${j['access_token'] ?? ''}'.isEmpty) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('这段不是有效的账号 JSON')));
      return;
    }
    try {
      final f = _file;
      f.parent.createSync(recursive: true);
      // 与 node 宿主同一份格式：refs 下一条 BUDDY_ACCOUNT_*，值是单引号标量
      final body = StringBuffer()
        ..writeln('version: 1')
        ..writeln('refs:')
        ..writeln("  BUDDY_ACCOUNT_MOBILE: '$raw'")
        ..writeln('records: {}');
      f.writeAsStringSync(body.toString());
      LocalEngineHost.reloadJethub();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await _check();
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已保存，网关会重新读取')));
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$e')));
    }
  }

  Map<String, Object?>? _tryJson(String s) {
    try {
      final v = jsonDecode(s);
      return v is Map ? v.map((k, x) => MapEntry('$k', x)) : null;
    } on FormatException {
      return null;
    }
  }
}
