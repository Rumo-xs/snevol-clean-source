import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/core/models.dart';

/// 模型选择必须跨重启记住 —— 之前每次启动都跳回列表第一个。
class _ModelClient extends EngineClient {
  _ModelClient(this.saved) : super(baseUrl: 'http://127.0.0.1:1', token: 't');

  String saved;
  List<ProviderInfo> list = [
    ProviderInfo(
      id: 'fake',
      label: 'Fake',
      protocol: 'openai',
      baseUrl: 'https://example.invalid/v1',
      hasKey: true,
      keyMasked: 'sk',
      models: [
        ModelInfo(id: 'aaa-first', label: 'A', ctxIn: 128000, ctxOut: 8192, priceIn: 0.5, priceOut: 1.5, quality: const {'prose': 3}, caps: const ['chat']),
        ModelInfo(id: 'zzz-second', label: 'Z', ctxIn: 128000, ctxOut: 8192, priceIn: 0.5, priceOut: 1.5, quality: const {'prose': 3}, caps: const ['chat']),
      ],
    ),
  ];

  @override
  Future<List<ProviderInfo>> providers() async => list;

  @override
  Future<Map<String, String>> agentModels() async =>
      {if (saved.isNotEmpty) 'agent': saved};

  @override
  Future<Map<String, ModelPref>> setAgentModel(String agent, String ref) async {
    saved = ref;
    return {};
  }

  @override
  Future<Map<String, ModelPref>> prefs() async => {};
}

void main() {
  test('选过的模型重启后还在（不回退到第一个）', () async {
    final fake = _ModelClient('');
    final state = AppState(client: fake);
    addTearDown(state.dispose);

    await state.refreshProviders();
    expect(state.activeModel, 'fake/aaa-first', reason: '没存过时用第一个');

    state.selectModel('fake/zzz-second');
    // selectModel 内部异步落盘
    await Future<void>.delayed(Duration.zero);
    expect(fake.saved, 'fake/zzz-second');

    // 模拟重启：新 state 走同一套启动顺序
    final again = AppState(client: fake);
    addTearDown(again.dispose);
    await again.refreshProviders();
    await again.loadDrafterModel();
    expect(again.activeModel, 'fake/zzz-second', reason: '应恢复上次选的模型');
  });

  test('存的模型已被删掉时退回第一个，不能留一个不存在的 ref', () async {
    final fake = _ModelClient('fake/model-that-is-gone');
    final state = AppState(client: fake);
    addTearDown(state.dispose);

    await state.refreshProviders();
    await state.loadDrafterModel();
    expect(state.activeModel, 'fake/aaa-first');
  });

  test('厂商被删掉时同样退回第一个', () async {
    final fake = _ModelClient('gone-provider/some-model');
    final state = AppState(client: fake);
    addTearDown(state.dispose);

    await state.refreshProviders();
    await state.loadDrafterModel();
    expect(state.activeModel, 'fake/aaa-first');
  });
}
