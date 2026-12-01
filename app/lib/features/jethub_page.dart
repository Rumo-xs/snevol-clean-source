import '../core/agent_debug.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_state.dart';
import '../core/ink_title.dart';
import '../core/ink_ui.dart';
import '../core/jethub_client.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import '../widgets/page_header.dart';
import '../mobile/jethub_account.dart';
import 'jethub_account_bill.dart';
import 'jethub_dialogs.dart';

/// 设置 › JetHub：本机宿主的渠道与账号管理。
///
/// 数据全部来自引擎的 `/v1/jethub/*`（宿主 RPC 的收口），界面拿不到任何明文令牌。
/// 签到是外部动作，按用户要求**点一次就执行一次**，不加二次确认；
/// 只有"全渠道签到"会串好几个上游，耗时较长，所以走 _busy 锁。
class JethubPage extends StatefulWidget {
  const JethubPage({super.key, required this.state});

  final AppState state;

  @override
  State<JethubPage> createState() => _JethubPageState();
}

class _JethubPageState extends State<JethubPage> {
  late JethubClient _api;
  JethubSummary? _summary;
  List<JethubChannel> _channels = const [];
  List<JethubAccount> _accounts = const [];
  String _selected = '';
  bool _busy = false;
  bool _loadingAccounts = false;
  /// 没账号的渠道默认收起。
  bool _showIdleChannels = false;
  String _note = '';
  /// 每个渠道上一次真查积分的时间：防止来回切渠道时反复打上游。
  final Map<String, DateTime> _lastLive = {};
  /// 最近一次生成的登录链接：浏览器打不开时还能复制出去手动开。
  String _loginUrl = '';

  /// Dart 登录（手机 / 平板）：进行中的 accountId 与提示。
  String _dartAccountId = '';
  String _dartNote = '';
  bool _dartBusy = false;
  Timer? _dartPoll;

  Timer? _poll;

  @override
  void initState() {
    super.initState();
    final c = widget.state.client;
    _api = JethubClient(baseUrl: c.baseUrl, token: c.token, local: c.local);
    _load();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _dartPoll?.cancel();
    super.dispose();
  }

  /// 交给系统浏览器。走平台通道而不是插件：整个 App 只有这一个平台调用。
  Future<bool> _openInBrowser(String url) async {
    try {
      final ok = await const MethodChannel('snevol/platform')
          .invokeMethod<bool>('openUrl', {'url': url});
      return ok == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 手机上的"自行登录"：申请登录地址 → 拉起浏览器 → 轮询回填。
  ///
  /// 这条链路在桌面上由 node 宿主的 `account.create` / `login.poll` 承担；
  /// 手机上换成引擎里的纯 Dart 实现（`jethub_login.dart`），
  /// 凭据写进同一份 `credentials.yaml`，网关重启后照样认。
  Future<void> _dartLogin() async {
    if (_dartBusy) return;
    setState(() {
      _dartBusy = true;
      _dartNote = '正在申请登录地址…';
      _loginUrl = '';
    });
    try {
      final r = await _api.createAccount('buddy');
      if (r.url.isEmpty) throw StateError('没有拿到登录地址');
      _loginUrl = r.url;
      _dartAccountId = r.accountId;
      final opened = await _openInBrowser(r.url);
      if (!mounted) return;
      setState(() {
        _dartBusy = false;
        _dartNote = opened ? '已在浏览器打开登录页' : '复制下面的链接到浏览器';
      });
      _startDartPoll();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _dartBusy = false;
        _dartNote = '申请失败：$e';
      });
    }
  }

  void _startDartPoll() {
    _dartPoll?.cancel();
    var ticks = 0;
    _dartPoll = Timer.periodic(const Duration(seconds: 2), (t) async {
      ticks++;
      // 5 分钟上限，和引擎侧的会话 TTL 一致
      if (ticks > 150 || _dartAccountId.isEmpty) {
        t.cancel();
        return;
      }
      try {
        final done = await _api.pollLogin('buddy', _dartAccountId);
        if (!done || !mounted) return;
        t.cancel();
        setState(() {
          _dartNote = '登录成功，账号已写入本机。';
          _loginUrl = '';
        });
      } catch (e) {
        agentTrace('warn', '_startDartPoll 失败：$e');
        // 轮询期间的临时失败不打断，下一拍再试
      }
    });
  }

  Widget _dartLoginCard() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: T.paper,
        borderRadius: BorderRadius.circular(T.panelRadius),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('JetHub 账号', style: ui(12.5, weight: FontWeight.w600)),
              const SizedBox(width: 8),
              Text('buddy / workbuddy', style: ui(10.5, color: T.textFaint)),
              const Spacer(),
              FilledButton(
                onPressed: _dartBusy ? null : _dartLogin,
                child: Text(_dartBusy ? '申请中…' : '用浏览器登录'),
              ),
            ],
          ),
          if (_dartNote.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(_dartNote, style: ui(11.5, color: T.textDim, height: 1.6)),
          ],
          if (_loginUrl.isNotEmpty) ...[
            const SizedBox(height: 6),
            SelectableText(_loginUrl, style: ui(10.5, color: T.accent)),
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: _loginUrl));
                setState(() => _dartNote = '链接已复制，粘到浏览器里打开。');
              },
              child: const Text('复制链接'),
            ),
          ],
        ],
      ),
    );
  }

  /// 手机上跑的是 **Dart 网关**（`engine_dart/lib/src/jethub_dart.dart`），
  /// 不是 node 宿主：`/v1/models`、`/v1/chat/completions`、`/health` 都由它提供，
  /// 138 个 `buddy/*` 模型直连上游。所以这一页在手机上**不是空的**。
  ///
  /// 只有「签到 / 积分 / 13 个渠道的差异化登录」还留在 node 宿主里（另一套接口）。
  /// 之前这里整页判死、说"用不了"，把已经能用的 Dart 账号入口一起挡掉了 ——
  /// 手机窄屏走 MobileShell 时能看到那张卡片，平板宽屏走 PC Shell 却看不到，
  /// 同一个能力在两种外壳下表现不一致。
  static bool get _hostless => Platform.isAndroid || Platform.isIOS;

  Future<void> _load() async {
    setState(() => _busy = true);
    try {
      if (_hostless) {
        // 手机上宿主不在，但引擎会按本地凭据给渠道/账号。
        // 界面照常渲染 —— 签到和积分那类真需要宿主的动作，各自会提示。
        final chs = await _api.channels();
        if (!mounted) return;
        setState(() {
          _channels = chs;
          _note = '';
          if (_selected.isEmpty && chs.isNotEmpty) {
            final withAcc = chs.where((c) => c.accounts > 0).toList();
            _selected = withAcc.isNotEmpty ? withAcc.first.id : chs.first.id;
          }
        });
        if (_selected.isNotEmpty) await _loadAccounts(_selected);
        return;
      }
      // 一次往返拿全：以前 summary + channels 两次串行，每次新建连接在
      // Windows 上要付 ~250ms，一屏先白等半秒。
      final ov = await _api.overview();
      if (!mounted) return;
      setState(() {
        _summary = ov.summary;
        _channels = ov.channels;
        _note = '';
        if (_selected.isEmpty) {
          final first = ov.channels.where((c) => c.accounts > 0).toList();
          _selected = first.isNotEmpty
              ? first.first.id
              : (ov.channels.isNotEmpty ? ov.channels.first.id : '');
        }
      });
      if (_selected.isNotEmpty) await _loadAccounts(_selected, credits: false);
    } catch (e) {
      if (mounted) setState(() => _note = '读取失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadAccounts(String channel, {bool credits = false, bool silent = false}) async {
    // silent = 后台自动补数据：不盖住按钮、不改提示条、失败也不弹错，
    // 只是悄悄把数字换成新的。用户没点任何东西时不该看到任何等待态。
    if (!silent) {
      setState(() {
        _selected = channel;
        _loadingAccounts = true;
        if (credits) _note = '正在刷新积分…（要打上游，可能要十几秒）';
      });
    } else if (_selected != channel) {
      return; // 用户已经切走了，这批结果不再有意义
    }
    try {
      final list = await _api.accounts(channel, withCredits: credits);
      if (!mounted) return;
      if (silent && _selected != channel) return;
      setState(() {
        _accounts = list;
        if (credits && !silent) _note = '';
      });
      if (credits) _lastLive[channel] = DateTime.now();
      // 首屏拿到的是快照（或完全没有），这里自己补一次新的 —— 用户不需要点「刷新积分」。
      // 只补一次；同一渠道 30 秒内不重复补（来回切渠道不该反复打上游）。
      final last = _lastLive[channel];
      final cooled = last == null ||
          DateTime.now().difference(last) > const Duration(seconds: 30);
      if (!credits && cooled && list.any((a) => a.needsRefresh())) {
        await _loadAccounts(channel, credits: true, silent: true);
      }
    } catch (e) {
      if (!mounted) return;
      if (silent) {
        // 后台失败不打断任何人：数字保持快照值，标注上的「N 分钟前」已经说明了它是旧的
        return;
      }
      setState(() {
        _accounts = const [];
        _note = '账号读取失败：$e';
      });
    } finally {
      if (mounted && !silent) setState(() => _loadingAccounts = false);
    }
  }

  Future<void> _checkin({String channel = '', bool grow = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _note = grow
          ? '正在领成长积分…（单账号可能几分钟，可以先干别的）'
          : (channel.isEmpty ? '正在签到全部渠道…' : '正在签到…');
    });
    try {
      final res = await _api.checkin(channel, grow: grow);
      if (!mounted) return;
      final lines = res.lines
          .map((l) => '${l.label}：${l.skipped ? l.text : (l.ok ? l.text : '失败 · ${l.text}')}')
          .join('\n');
      final took = res.elapsedMs > 0 ? '（${(res.elapsedMs / 1000).toStringAsFixed(1)}s）' : '';
      // 结果先出来，积分随后台刷新到位 —— 原来这里 await 了一次上游查询，
      // 「签到完成」四个字要等十几秒才肯显示。
      setState(() => _note = '${lines.isEmpty ? '没有可签到的渠道' : lines} $took');
      if (_selected.isNotEmpty) {
        unawaited(_loadAccounts(_selected, credits: true, silent: true));
      }
    } catch (e) {
      if (mounted) setState(() => _note = '签到失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 新建账号：宿主开登录会话 → 外跳系统浏览器 → 轮询 login.poll 等回填。
  Future<void> _newAccount() async {
    if (_selected.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _note = '正在打开登录页…';
    });
    try {
      final created = await _api.createAccount(_selected);
      if (!mounted) return;
      if (created.url.isEmpty) {
        setState(() => _note = '宿主没有返回登录地址（该渠道可能不支持浏览器登录）');
        return;
      }
      setState(() => _loginUrl = created.url);
      await _openExternal(created.url);
      setState(() => _note = '已在浏览器打开登录页');
      _startPolling(_selected, created.accountId);
    } catch (e) {
      setState(() => _note = '打开登录页失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _startPolling(String channel, String accountId) {
    _poll?.cancel();
    var tries = 0;
    _poll = Timer.periodic(const Duration(seconds: 3), (t) async {
      tries += 1;
      if (tries > 40) {
        t.cancel();
        // 超时就清掉这条空壳：account.create 已经先建了记录，
        // 不清就会在列表里留下一个"昵称等于 id、永远用不了"的账号。
        try {
          await _api.deleteAccount(channel, accountId);
        } catch (e) {
          agentTrace('warn', '_startPolling 失败：$e');
          // 清理失败也不该糊住提示
        }
        if (!mounted) return;
        setState(() => _note = '等待登录超时（2 分钟），已清掉这条未完成的记录；要重试请再点「新建账号」。');
        await _load();
        return;
      }
      try {
        final done = await _api.pollLogin(channel, accountId);
        if (!done) return;
        t.cancel();
        if (!mounted) return;
        setState(() => _note = '登录完成，账号已写入宿主。');
        await _load();
      } catch (e) {
        agentTrace('warn', '_startPolling 失败：$e');
        // 轮询期间的临时失败不打断，下一拍再试
      }
    });
  }

  /// 旧的「手机上不可用」面板。现在已经没人调用 —— 手机走完整界面了。
  /// 留着是因为里面那段能力说明还有参考价值，等确认稳定后可以整段删掉。
  // ignore: unused_element
  Widget _hostlessPanel(BuildContext context) {
    return Column(
      children: [
        const PageHeader(
          title: 'JetHub',
          meta: 'Dart 网关 · 127.0.0.1:8472',
          trailing: [],
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(PageHeader.padLeft, 0, 22, 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _dartLoginCard(),
                const SizedBox(height: 14),
                JethubAccountCard(state: widget.state),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: T.paper,
                    borderRadius: BorderRadius.circular(T.panelRadius),
                    border: Border.all(color: T.inkLine),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('这一页能做什么', style: ui(12.5, weight: FontWeight.w600)),
                      const SizedBox(height: 8),
                      Text(
                        '✓ 登录：点「用浏览器登录」，登录完成后账号自动写进本机，不用重启。\n'
                        '✓ 模型调用：buddy/* 那批模型由 Dart 网关直连上游，不经过 node。\n'
                        '✓ 兜底：桌面端的 credentials.yaml 里 BUDDY_ACCOUNT_… 那段 JSON '
                        '也可以直接粘进来（下面那张卡）。\n'
                        '✗ 签到 / 积分 / 13 个渠道的差异化登录：只在桌面端的 node 宿主里。',
                        style: ui(12, color: T.textDim, height: 1.85),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 外跳系统浏览器。
  ///
  /// **不能用 `cmd /c start "" <url>`**：cmd 会把整条命令行重新解析一遍，
  /// 而登录链接是 `.../login?platform=ide&state=<uuid>` —— 里面的 `&` 被当成
  /// 命令分隔符，浏览器只开到 `?platform=ide`，`state` 那一半丢了，
  /// 于是登录永远回填不回来（表现就是"链接有问题 / 登录了但没反应"）。
  /// rundll32 与 explorer 都不经 shell 解析，URL 原样交给默认浏览器。
  Future<void> _openExternal(String url) async {
    // Android/iOS：走平台通道直接唤起系统浏览器。
    //
    // 以前这里只弹一个「复制这个链接」的对话框 —— 明明 Kotlin 侧早就有 openUrl，
    // 却让用户在手机上手动复制粘贴，登录平白多两步。那才是真正的阉割点。
    if (Platform.isAndroid || Platform.isIOS) {
      final ok = await openExternalUrl(url);
      if (ok) return;
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: T.surfaceAlt,
          title: const Text('复制这个链接'),
          content: SelectableText(url, style: const TextStyle(fontSize: 13)),
          actions: [
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: url));
                Navigator.pop(ctx);
              },
              child: const Text('复制并关闭'),
            ),
          ],
        ),
      );
      return;
    }
    if (Platform.isWindows) {
      try {
        await Process.start('rundll32', ['url.dll,FileProtocolHandler', url]);
        return;
      } on ProcessException {
        await Process.start('explorer.exe', [url]);
        return;
      }
    }
    if (Platform.isMacOS) {
      await Process.start('open', [url]);
    } else {
      await Process.start('xdg-open', [url]);
    }
  }

  Future<void> _exportBackup() async {
    setState(() => _busy = true);
    try {
      final path = await _api.exportBackup();
      if (mounted) setState(() => _note = path.isEmpty ? '导出失败：宿主没有返回路径' : '已导出到 $path');
    } catch (e) {
      if (mounted) setState(() => _note = '导出失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sum = _summary;
    return Column(
      children: [
        PageHeader(
          title: 'JetHub',
          meta: sum == null
              ? '读取中…'
              : '${sum.channels} 个渠道 · ${sum.models} 个模型 · ${sum.accounts} 个账号 · 网关 ${sum.gatewayAddress}',
          trailing: [
            InkButton(label: '一键签到', onTap: _busy ? null : () => _checkin()),
            InkButton(label: '导出备份', onTap: _busy ? null : _exportBackup),
            InkButton(label: '刷新', onTap: _busy ? null : _load),
          ],
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(PageHeader.padLeft, 0, 22, 18),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(width: 320, child: _channelPanel()),
                const SizedBox(width: 8),
                Expanded(child: _accountPanel()),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _channelPanel() {
    // 有账号的排前面，没账号的收起来：14 个渠道里通常只有两三个真在用，
    // 全铺开会让人以为"一堆渠道都是空的"。
    final live = _channels.where((c) => c.accounts > 0).toList();
    final idle = _channels.where((c) => c.accounts == 0).toList();

    return InkPanel(
      padding: const EdgeInsets.fromLTRB(10, 14, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: [
                Text('渠道', style: ui(12, color: T.textDim, weight: FontWeight.w600)),
                const Spacer(),
                Text('${live.length} 个有账号', style: ui(10.5, color: T.textFaint)),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: ListView(
              children: [
                for (final c in live) ...[
                  _channelRow(c),
                  const SizedBox(height: 4),
                ],
                if (live.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(6, 8, 6, 12),
                    child: Text(
                      '还没有任何渠道有账号。\n选一个渠道，点「＋新建账号」用浏览器登录。',
                      style: ui(10.5, color: T.textFaint, height: 1.7),
                    ),
                  ),
                if (idle.isNotEmpty)
                  InkWell(
                    onTap: () => setState(() => _showIdleChannels = !_showIdleChannels),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(6, 8, 6, 8),
                      child: Row(
                        children: [
                          Icon(_showIdleChannels ? Icons.expand_more : Icons.chevron_right,
                              size: 14, color: T.textFaint),
                          const SizedBox(width: 4),
                          Text('${idle.length} 个渠道没账号',
                              style: ui(10.5, color: T.textFaint)),
                        ],
                      ),
                    ),
                  ),
                if (_showIdleChannels)
                  for (final c in idle) ...[
                    _channelRow(c),
                    const SizedBox(height: 4),
                  ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _channelRow(JethubChannel c) {
    final on = c.id == _selected;
    final dot = c.excluded
        ? T.borderStrong
        : (c.accounts == 0 ? T.textFaint : (c.closed ? T.red : T.green));
    return GestureDetector(
      onTap: () => _loadAccounts(c.id),
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
        decoration: BoxDecoration(
          color: on ? const Color(0x142A2723) : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(c.label, style: ui(13, weight: FontWeight.w500)),
                  const SizedBox(height: 2),
                  Text(
                    c.excluded
                        ? '${c.id} · 已在目录中排除'
                        : '${c.id} · ${c.accounts} 个账号 · ${c.models} 个模型',
                    style: ui(10.5, color: T.textFaint),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _accountPanel() {
    final channel = _channels.where((c) => c.id == _selected).toList();
    final label = channel.isEmpty ? _selected : channel.first.label;
    return InkPanel(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: InkTitle.style(19)),
          const SizedBox(height: 2),
          Text(
            channel.isEmpty ? '' : '${channel.first.id} 渠道 · ${channel.first.accounts} 个账号',
            style: ui(10.5, color: T.textFaint),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              InkButton(
                label: '刷新积分',
                dense: true,
                onTap: _busy || _selected.isEmpty
                    ? null
                    : () => _loadAccounts(_selected, credits: true),
              ),
              const SizedBox(width: 6),
              InkButton(
                label: '签到（本渠道）',
                dense: true,
                onTap: _busy || _selected.isEmpty ? null : () => _checkin(channel: _selected),
              ),
              // 成长任务另开一个人口：宿主那边单账号 90–270 秒、全串行。
              // 混进「签到」里会让签到看起来永远很慢 —— 这才是原来那句
              // 「远不如原生」的来源。
              if (_selected.isNotEmpty)
                PopupMenuButton<bool>(
                  tooltip: '更多签到方式',
                  padding: EdgeInsets.zero,
                  splashRadius: 12,
                  icon: const Icon(Icons.more_vert, size: 15, color: T.textFaint),
                  onSelected: (grow) => _checkin(channel: _selected, grow: grow),
                  itemBuilder: (_) => [
                    PopupMenuItem<bool>(
                      value: true,
                      height: 40,
                      child: Text('连成长任务一起领（较慢）', style: ui(11.5)),
                    ),
                  ],
                ),
              const SizedBox(width: 6),
              if (channel.isNotEmpty && channel.first.loginSupported)
                InkButton(
                  label: '＋ 新建账号',
                  kind: InkButtonKind.ink,
                  dense: true,
                  onTap: _busy || _selected.isEmpty ? null : _newAccount,
                )
              else if (channel.isNotEmpty)
                // 静态 Key 渠道没有浏览器登录（宿主的 account.create 会直接
                // `unknown provider`）。不给入口，比给了再报错体面。
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Text('静态 Key 渠道 · 无需账号',
                      style: ui(10.5, color: T.textFaint)),
                ),
              const Spacer(),
              if (_loadingAccounts) Text('读取中…', style: ui(10.5, color: T.textFaint)),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: _accounts.isEmpty
                ? _emptyAccounts()
                : ListView.separated(
                    itemCount: _accounts.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (_, i) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _accountCard(_accounts[i]),
                        JethubAccountBill(
                          api: _api,
                          channel: _selected,
                          accountId: _accounts[i].id,
                        ),
                      ],
                    ),
                  ),
          ),
          if (_note.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
              decoration: BoxDecoration(
                color: const Color(0x0F2A2723),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(_note, style: ui(10.5, color: T.textDim, height: 1.7)),
                  ),
                  if (_loginUrl.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    InkButton(
                      label: '复制链接',
                      dense: true,
                      onTap: () async {
                        await Clipboard.setData(ClipboardData(text: _loginUrl));
                        if (mounted) setState(() => _note = '登录链接已复制，可粘到浏览器手动打开。');
                      },
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 副标题：优先说「还能用多少」，再说这是实时值还是上次的结果。
  ///
  /// 以前固定写「点刷新积分」——把「这里可以点」当成了状态说明，
  /// 于是每次打开页面都像在催用户手动点一次。
  String _creditSubtitle(JethubAccount a) {
    if (!a.creditsKnown) return '正在后台获取…';
    final parts = <String>[];
    if (a.available != null) parts.add('可用 ${JethubAccount.fmt(a.available)}');
    if (a.packageCount > 0) parts.add('${a.packageCount} 个包');
    final age = a.ageLabel;
    if (age != null) parts.add(age);
    return parts.isEmpty ? '积分' : parts.join(' · ');
  }

  Widget _emptyAccounts() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('尚未配置账号', style: ui(13, color: T.textDim)),
          const SizedBox(height: 6),
          Text('点「＋ 新建账号」用系统浏览器登录后回填',
              style: ui(10.5, color: T.textFaint)),
        ],
      ),
    );
  }

  Widget _accountCard(JethubAccount a) {
    final expiry = a.expiry;
    final expiryText = expiry == null
        ? '长期凭证'
        : '${expiry.year}-${expiry.month.toString().padLeft(2, '0')}-${expiry.day.toString().padLeft(2, '0')} 到期';
    return GestureDetector(
      onTap: () => showJethubAccountDialog(
        context,
        account: a,
        onCheckin: () async {
          Navigator.of(context).pop();
          await _checkin(channel: _selected);
        },
      ),
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        decoration: BoxDecoration(
          color: T.surfaceAlt,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: T.inkLineFaint),
        ),
        child: Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: a.enabled ? T.green : T.textFaint,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(a.nickname, style: ui(13, weight: FontWeight.w500)),
                  const SizedBox(height: 2),
                  Text('${a.id} · $expiryText${a.enabled ? '' : ' · 未开启'}',
                      style: ui(10.5, color: T.textFaint),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                ],
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                // 未查询就画「—」：这里画 0 会被读成"这个号没积分"，是两件事
                Text(
                  a.creditsKnown ? JethubAccount.fmt(a.credits) : '—',
                  style: number(15,
                      color: a.creditsKnown ? T.text : T.textFaint),
                ),
                Text(
                  _creditSubtitle(a),
                  style: ui(9.5, color: T.textFaint),
                ),
              ],
            ),
            const SizedBox(width: 6),
            // 删除账号。宿主早就有 `account.delete`，之前只在「登录超时清空壳」
            // 时用，界面上没有入口 —— 想删一个号只能去宿主后台。
            InkWell(
              onTap: () => _confirmDelete(a),
              borderRadius: BorderRadius.circular(T.radiusSm),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(Icons.delete_outline, size: 15, color: T.textFaint),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 删账号要二次确认：宿主会连凭据一起清掉，不是「从列表里藏起来」。
  Future<void> _confirmDelete(JethubAccount a) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('删除账号', style: ui(14, weight: FontWeight.w600)),
        content: Text(
          '删除「${a.nickname}」(${a.id})？\\n'
          '这个渠道的凭据会从宿主移除，已生成的模型列表与用量记录保留。',
          style: ui(11.5, color: T.textDim, height: 1.6),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text('取消', style: ui(11.5))),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('删除', style: ui(11.5, color: T.red))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await _api.deleteAccount(_selected, a.id);
      await _loadAccounts(_selected, credits: true);
      if (mounted) setState(() => _note = '已删除账号 ${a.nickname}');
    } catch (e) {
      if (mounted) setState(() => _note = '删除失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}
