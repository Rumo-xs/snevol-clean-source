/// Snevol 后端引擎（Dart 实现）。
///
/// 对位关系：
///   engine/snevol/paths.py   → lib/src/paths.dart
///   engine/snevol/textio.py  → lib/src/textio.dart (+ gb18030.dart)
///   engine/snevol/project/store.py → lib/src/store.dart（下一步）
///
/// 重构期的硬规矩：**同一份 prompts / providers / project 目录，两个实现互通**。
/// 所以这里只搬行为，不改数据格式、不改 HTTP 契约。
library;

export 'src/doc_xml.dart'
    show DocBlock, DocSpan, isImageBlock, looksLikeDocXml, mdToXml,
        parseBlocks, xmlToMd, xmlToPlain;
export 'src/gb18030.dart' show decodeGb18030;
export 'src/http_api.dart'
    show ApiError, EngineServer, LocalEngine, LocalError, maxBodyBytes;
export 'src/plot_model.dart'
    show
        CurvePoint,
        PlanBeat,
        PlanChapter,
        PlotProgram,
        PlotPromise,
        PlotStore,
        PlotUnit,
        Rung,
        plotRingCn,
        plotRings,
        plotStages,
        plotTypeCn,
        plotTypes,
        plotCardFor;
export 'src/plot_check.dart' show PlotIssue, PlotReport, checkChapters, checkCurve, checkProgram, checkUnits;
export 'src/plot_engine.dart' show PlotBuild, PlotEngine;
export 'src/runtime.dart' show engineVersion;
export 'src/ids.dart' show nextId, slugify, validPid;
export 'src/import_book.dart'
    show ImportedChapter, ImportResult, importEbook, importFormats, splitChapters;
export 'src/json_writer.dart' show writeJson;
export 'src/models.dart'
    show Chapter, Character, CharState, Debt, Fact, Project, Scene, Volume;
export 'src/absorb.dart' show AbsorbOutcome, Absorber;
export 'src/agent_jobs.dart' show AgentJob, AgentJobStore;
export 'src/agent.dart'
    show
        Agent,
        AgentEvent,
        AgentRuns,
        ChatStore,
        agentPrompt,
        callSignature,
        foldOldToolResults,
        maxRunSeconds,
        maxSteps,
        shouldDelegateWrite,
        writeReplaceWaste;
export 'src/credits.dart' show BalanceReader, CreditLedger, balanceRow;
export 'src/decision_ledger.dart' show Decision, DecisionLog;
export 'src/context.dart'
    show ContextBlock, ContextPack, assemble, defaultBudget;
export 'src/write_batch.dart' show WriteBatch;
export 'src/write_router.dart'
    show WriteIntent, batchWriteRange, chapterIdForNumber, classifyWrite;
export 'src/write_plan.dart' show WritePlan, planWrite;
export 'src/write_craft.dart'
    show Beat, BeatResult, planBeats, draftByBeats, polish, charsFromBrief, craftSummary;
export 'src/write_review.dart' show ReviewResult, reviewProse;
export 'src/llm.dart'
    show
        LlmClient,
        LlmDelta,
        LlmError,
        LlmReply,
        ModelSpec,
        ProviderSpec,
        Registry,
        ToolCall,
        Usage,
        sseData;
export 'src/tools.dart' show ToolSpec, Tools, specialtyTools;
export 'src/book_assets.dart' show BookAssets, imageExts, maxImageBytes;
export 'src/tts.dart' show TtsService;
export 'src/tts_cloud.dart' show TtsAudio, TtsError, synthCloud;
export 'src/tts_script.dart' show SpeechKind, SpeechSegment, parseSpeech;
export 'src/tts_ffmpeg.dart'
    show FfmpegTools, concatAudio, locateFfmpeg, probeDuration, saveFfmpegPath;
export 'src/tts_backend.dart'
    show CloneVoice, TtsBackend, TtsCatalog, TtsModelSpec, TtsPresetVoice, TtsSettings;
export 'src/tts_voice.dart' show TtsCast, TtsVoice, VoiceAssignment, builtinVoices;
export 'src/jethub_host.dart' show JetHubHost, jetHubLogTail;
export 'src/jethub_dart.dart' show JethubDart;
export 'src/jethub.dart'
    show JethubClient, JethubError, JethubService, channelLabels, loginSupported;
export 'src/knowledge.dart'
    show Chunk, Hit, KDoc, KnowledgeBase, chunkText, formatHits, tokenize;
export 'src/brain.dart'
    show BrainHit, BrainIndex, BrainMemory, BrainNode, BrainStore;
export 'src/paths.dart' show Paths, joinPath;
export 'src/prompt_store.dart' show PromptMissing, PromptStore;
export 'src/prefs_ledger.dart'
    show Preference, PrefsLedger, normalizeKind, prefKinds;
export 'src/sha1.dart' show sha1Hex;
export 'src/runtime.dart'
    show
        CallRecord,
        CancelToken,
        JobCancelled,
        JobPriority,
        JobQueue,
        JobSnapshot,
        JobState,
        UsageLog;
export 'src/skills.dart' show SkillError, SkillMeta, SkillStore, slugifySkill;
export 'src/selfcheck.dart'
    show
        CheckItem,
        CheckReport,
        auditDraft,
        countChars,
        paragraphsOf,
        parsePrefsVerdict,
        prefsAuditPrompt;
export 'src/task_runner.dart' show TaskRunner, chapterAttempts;
export 'src/task_tree.dart' show BookTask, TaskNode, TaskStore, taskKinds;
export 'src/run_ledger.dart'
    show
        RunLedger,
        chaptersInInstruction,
        ledgerNudgeAt,
        ledgerReadPage,
        maxChapterAppends,
        maxChapterOverwrites,
        stageHint;
export 'src/store_api.dart' show StoreApi;
export 'src/style.dart' show StyleProfile, analyzeBook, analyzeStyle;
export 'src/zip.dart' show ZipEntry, ZipError, readZip, unzip, writeZip;
export 'src/epub.dart' show buildEpub;
export 'src/store.dart'
    show
        ProjectStore,
        // v2（拆文件 + 追加日志）。与 v1 同接口，可 A/B。
        ProjectStoreV2,
        backupName,
        contentHash,
        countWords,
        historyDir,
        maxChapterBytes,
        maxSnapshots;
export 'src/textio.dart'
    show DecodedText, decodeBytes, hasReplacement, looksBinary, readJson, readText;
