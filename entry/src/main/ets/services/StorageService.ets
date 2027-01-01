/**
 * 存储服务 — Cloud Kit RdbStore CRUD
 *
 * 使用 RdbStore（Cloud Kit 端云同步）替代 Preferences。
 * 数据库初始化由 DatabaseHelper 在 EntryAbility 中完成，
 * 本服务仅提供业务 CRUD 接口。
 */

import { relationalStore } from '@kit.ArkData'
import { fileIo as fs } from '@kit.CoreFileKit'
import { dbHelper } from './DatabaseHelper'
import { Conversation } from '../models/Conversation'
import { Memory } from '../models/Memory'
import { Message } from '../models/Message'
import { ApiConfig, ManagedApiConfig, ApiModelEntry, ActiveApiContext } from '../models/ApiConfig'
import { STORAGE_KEYS } from '../common/Constants'
import { stripAiDisclaimer, AI_DISCLAIMER_TEXT } from '../common/Utils'
import { syncService } from './SyncService'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN = 0x0001
const TAG = 'StorageService'

/** 会话兜底日志信封（写前日志 WAL：写库前先落盘，写库失败/崩溃时会话仍可从文件恢复） */
interface ConversationJournal {
  id: string
  savedAt: number
  conversation: Conversation
}

class StorageService {
  private initPromise: Promise<void> | null = null
  /** 对话保存队列：写库串行化，杜绝并发事务冲突（如 onDone 自动保存与返回键保存重叠） */
  private convSaveQueue: Promise<boolean> = Promise.resolve(true)
  /** 应用上下文（解析兜底日志目录 filesDir/conversation_journal） */
  private appContext: Context | null = null
  /** 已知未入库的日志对话 id（存在对应日志文件），用于触发恢复重试 */
  private pendingJournalIds: string[] = []

  /** 等待数据库就绪（阻塞直到 dbHelper.init 完成）；随后准备兜底日志目录并尝试恢复未入库对话 */
  async init(context?: Context): Promise<void> {
    if (this.initPromise) return this.initPromise
    this.initPromise = dbHelper.waitForReady().then(async (): Promise<void> => {
      if (context) {
        this.appContext = context
        this.ensureJournalDir()
        // 启动恢复：重放未入库的兜底日志（单条失败保留文件，不阻塞启动）
        await this.recoverJournals()
      }
    })
    return this.initPromise
  }

  private getStore(): relationalStore.RdbStore | null {
    return dbHelper.getStore()
  }

  private safeGetReal(result: relationalStore.ResultSet, col: string, def: number): number {
    try {
      const v = result.getDouble(result.getColumnIndex(col))
      return (v != undefined && !isNaN(v)) ? v : def
    } catch (_) { return def }
  }

  private safeGetLong(result: relationalStore.ResultSet, col: string, def: number): number {
    try {
      const v = result.getLong(result.getColumnIndex(col))
      return (v != undefined) ? v : def
    } catch (_) { return def }
  }

  // ════════════ 设置（Settings 表）════════════

  async getString(key: string, def: string = ''): Promise<string> {
    const store = this.getStore()
    if (!store) return def
    try {
      const pred = new relationalStore.RdbPredicates('SETTINGS')
      pred.equalTo('key', key)
      const result = await store.query(pred)
      if (result.goToFirstRow()) {
        const val = result.getString(result.getColumnIndex('value'))
        result.close()
        return val ?? def
      }
      result.close()
      return def
    } catch (err) {
      return def
    }
  }

  async setString(key: string, value: string): Promise<void> {
    const store = this.getStore()
    if (!store) return
    try {
      const vb: relationalStore.ValuesBucket = { 'key': key, 'value': value }
      await store.insert('SETTINGS', vb, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE)
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setString failed: %{public}s', JSON.stringify(err))
    }
  }

  async getBoolean(key: string, def: boolean = false): Promise<boolean> {
    const val = await this.getString(key, def ? 'true' : 'false')
    return val === 'true'
  }

  async setBoolean(key: string, value: boolean): Promise<void> {
    await this.setString(key, value ? 'true' : 'false')
  }

  // ════════════ 对话（Conversations 表）════════════

  // ── 兜底日志（WAL）：写库前先落盘，确保会话绝不丢失 ──

  private journalDirPath(): string {
    if (!this.appContext) return ''
    return this.appContext.filesDir + '/conversation_journal'
  }

  private ensureJournalDir(): string {
    const dir = this.journalDirPath()
    if (dir.length === 0) return ''
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true)
      }
      return dir
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'ensureJournalDir failed: %{public}s', JSON.stringify(err))
      return ''
    }
  }

  /** id 仅含时间戳与 base36 随机段，防御性过滤后作文件名 */
  private safeFileName(id: string): string {
    return id.replace(/[^a-zA-Z0-9_-]/g, '_')
  }

  private writeJournal(c: Conversation): void {
    const dir = this.ensureJournalDir()
    if (dir.length === 0) {
      hilog.warn(DOMAIN, TAG, 'Journal skipped: no context/filesDir')
      return
    }
    try {
      const entry: ConversationJournal = {
        id: c.id,
        savedAt: Date.now(),
        conversation: c
      }
      const file = fs.openSync(dir + '/' + this.safeFileName(c.id) + '.json',
        fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE)
      fs.writeSync(file.fd, JSON.stringify(entry))
      fs.closeSync(file)
      if (!this.pendingJournalIds.includes(c.id)) {
        this.pendingJournalIds.push(c.id)
      }
    } catch (err) {
      // 日志写失败仍会尝试写库；两边都失败时由调用方 toast 告知用户
      hilog.error(DOMAIN, TAG, 'writeJournal failed: id=%{public}s, %{public}s',
        c.id, JSON.stringify(err))
    }
  }

  private removeJournal(id: string): void {
    const dir = this.journalDirPath()
    if (dir.length === 0) return
    try {
      fs.unlinkSync(dir + '/' + this.safeFileName(id) + '.json')
    } catch (_) {
      // 文件不存在等情况忽略
    }
    const idx = this.pendingJournalIds.indexOf(id)
    if (idx >= 0) {
      this.pendingJournalIds.splice(idx, 1)
    }
  }

  /** 读取全部未入库的日志对话（每个文件一条；损坏文件跳过并记录） */
  private readPendingJournals(): Conversation[] {
    const dir = this.ensureJournalDir()
    if (dir.length === 0) return []
    let files: string[] = []
    try {
      files = fs.listFileSync(dir)
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'listJournal failed: %{public}s', JSON.stringify(err))
      return []
    }
    const result: Conversation[] = []
    for (let i = 0; i < files.length; i++) {
      if (!files[i].endsWith('.json')) continue
      try {
        const text = fs.readTextSync(dir + '/' + files[i])
        const entry = JSON.parse(text) as ConversationJournal
        if (entry.conversation && entry.conversation.id && entry.conversation.id.length > 0) {
          result.push(entry.conversation)
        }
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'readJournal failed: %{public}s, %{public}s',
          files[i], JSON.stringify(err))
      }
    }
    return result
  }

  /**
   * 兜底恢复：把日志目录中尚未入库的对话重放进数据库。
   * 单条成功即删文件；失败保留文件（数据仍安全在磁盘上），记入 pending 待下次重试。
   */
  async recoverJournals(): Promise<void> {
    const store = this.getStore()
    if (!store) return
    const pending = this.readPendingJournals()
    for (let i = 0; i < pending.length; i++) {
      const c = pending[i]
      try {
        await store.insert('CONVERSATIONS', this.conversationToVB(c),
          relationalStore.ConflictResolution.ON_CONFLICT_REPLACE)
        this.removeJournal(c.id)
        hilog.info(DOMAIN, TAG, 'Journal recovered: id=%{public}s, title=%{public}s',
          c.id, c.title)
      } catch (err) {
        if (!this.pendingJournalIds.includes(c.id)) {
          this.pendingJournalIds.push(c.id)
        }
        hilog.error(DOMAIN, TAG, 'Journal recover failed (kept on disk): id=%{public}s, %{public}s',
          c.id, JSON.stringify(err))
      }
    }
  }

  // ── 写库 ──

  /** 对话 → 行数据（UPSERT 共用） */
  private conversationToVB(c: Conversation): relationalStore.ValuesBucket {
    const lastMsg = c.messages.length > 0
      ? c.messages[c.messages.length - 1].content
      : ''
    const preview: string = typeof lastMsg === 'string'
      ? lastMsg.substring(0, 100)
      : ''
    const date: string = new Date(c.updatedAt).toLocaleDateString()
    const vb: relationalStore.ValuesBucket = {
      'id': c.id,
      'title': c.title,
      'model': c.model || '',
      'preview': preview,
      'date': date,
      'messages': JSON.stringify(c.messages),
      'created_at': c.createdAt,
      'updated_at': c.updatedAt,
      'system_prompt': c.systemPrompt || '',
      'temperature': c.temperature,
      'max_tokens': c.maxTokens,
      'top_p': c.topP,
      'thinking': c.deepThinking ? 1 : 0,
      'is_deleted': c.isDeleted ? 1 : 0
    }
    return vb
  }

  /**
   * 保存单个对话（热路径：聊天页每条消息只写一行，不再全量 load + 全量重写）。
   * 返回 false 表示写库失败（日志文件已兜底保留，调用方必须提示用户）。
   *
   * 兜底三重保障（确保会话绝不丢失）：
   * 1. 写前日志（WAL）：写库前先落盘 filesDir/conversation_journal/<id>.json
   * 2. 写库成功删除日志；失败保留日志并在下次保存前自动重试恢复
   * 3. loadConversations 合并未入库日志——即使永远写不进数据库，列表也始终显示该对话
   */
  saveSingleConversation(c: Conversation): Promise<boolean> {
    const run = this.convSaveQueue.then(async (): Promise<boolean> => {
      if (this.pendingJournalIds.length > 0) {
        await this.recoverJournals()
      }
      this.writeJournal(c)
      const store = this.getStore()
      if (!store) return false
      try {
        await store.insert('CONVERSATIONS', this.conversationToVB(c),
          relationalStore.ConflictResolution.ON_CONFLICT_REPLACE)
      } catch (err) {
        hilog.error(DOMAIN, TAG,
          'saveSingleConversation failed (journal kept): id=%{public}s, %{public}s',
          c.id, JSON.stringify(err))
        return false
      }
      this.removeJournal(c.id)
      return true
    })
    // 队列吞掉失败，保证后续保存仍会执行
    this.convSaveQueue = run.then((): boolean => true, (): boolean => false)
    return run
  }

  /**
   * 保存全部对话。返回 false 表示写库失败（调用方必须提示用户，不得静默继续）。
   *
   * 加固点（修复对话静默丢失事故）：
   * 1. 串行化队列：并发保存排队执行，不再出现"事务已在进行中"抛错被上层吞掉
   * 2. 逐条 UPSERT 替代 DELETE 全表 + 重插：任一行失败只跳过该行并记录 id，
   *    不再因一条"毒丸"数据整体回滚、后续保存永久失败
   * 3. beginTransaction 移入 try：事务开启失败也能安全回滚并上报
   */
  saveConversations(convs: Conversation[]): Promise<boolean> {
    const run = this.convSaveQueue.then(() => this.doSaveConversations(convs))
    // 队列吞掉失败，保证后续保存仍会执行
    this.convSaveQueue = run.then(() => true, () => false)
    return run
  }

  private async doSaveConversations(convs: Conversation[]): Promise<boolean> {
    const store = this.getStore()
    if (!store) return false
    let committed = false
    try {
      store.beginTransaction()
      for (const c of convs) {
        try {
          await store.insert('CONVERSATIONS', this.conversationToVB(c),
            relationalStore.ConflictResolution.ON_CONFLICT_REPLACE)
          if (c.isDeleted) {
            hilog.info(DOMAIN, TAG, 'Saving deleted conv: id=%{public}s, is_deleted=1', c.id)
          }
        } catch (rowErr) {
          // 单行失败：记录 id 便于定位毒丸数据，跳过该行，其余行照常提交
          hilog.error(DOMAIN, TAG,
            'saveConversations row skipped: id=%{public}s, %{public}s',
            c.id, JSON.stringify(rowErr))
        }
      }
      // 删除列表中不存在的行（真正被删除的对话），语义与旧全量替换一致
      if (convs.length === 0) {
        await store.executeSql('DELETE FROM CONVERSATIONS')
      } else {
        const keepIds: relationalStore.ValueType[] = convs.map((c: Conversation): string => c.id)
        const pred = new relationalStore.RdbPredicates('CONVERSATIONS')
        pred.notIn('id', keepIds)
        await store.delete(pred)
      }
      store.commit()
      committed = true
    } catch (err) {
      try {
        store.rollBack()
      } catch (_) {
        // 无事务可回滚时忽略
      }
      hilog.error(DOMAIN, TAG, 'saveConversations failed: %{public}s', JSON.stringify(err))
    }
    if (!committed) return false
    // 主动推送变更到云端（事务提交后）
    syncService.pushConversations().then(() => {
      hilog.info(DOMAIN, TAG, 'Push conversations OK')
    }).catch((err: Error) => {
      hilog.error(DOMAIN, TAG, 'Push conversations failed: %{public}s', JSON.stringify(err))
    })
    return true
  }

  async loadConversations(): Promise<Conversation[]> {
    const store = this.getStore()
    if (!store) {
      // 数据库不可用时仍返回日志兜底的对话，绝不因存储故障清空列表
      return this.readPendingJournals()
    }
    try {
      const pred = new relationalStore.RdbPredicates('CONVERSATIONS')
      pred.orderByDesc('updated_at')
      const result = await store.query(pred)
      const convs: Conversation[] = []
      while (result.goToNextRow()) {
        const rowId = result.getString(result.getColumnIndex('id')) ?? ''
        try {
          const msgJson = result.getString(result.getColumnIndex('messages'))
          convs.push({
            id: rowId,
            title: result.getString(result.getColumnIndex('title')) ?? '',
            model: result.getString(result.getColumnIndex('model')) ?? '',
            messages: msgJson ? this.stripLegacyDisclaimer(JSON.parse(msgJson) as Message[]) : [],
            createdAt: result.getLong(result.getColumnIndex('created_at')),
            updatedAt: result.getLong(result.getColumnIndex('updated_at')),
            systemPrompt: result.getString(result.getColumnIndex('system_prompt')) ?? '',
            temperature: this.safeGetReal(result, 'temperature', 0.8),
            maxTokens: this.safeGetLong(result, 'max_tokens', 393216),
            topP: this.safeGetReal(result, 'top_p', 1.0),
            deepThinking: (this.safeGetLong(result, 'thinking', 0) === 1),
            isDeleted: (this.safeGetLong(result, 'is_deleted', 0) === 1)
          })
        } catch (rowErr) {
          // 单行损坏（如 messages JSON 非法）：跳过该行并记录，不再拖垮整个列表
          hilog.error(DOMAIN, TAG,
            'loadConversations row skipped: id=%{public}s, %{public}s',
            rowId, JSON.stringify(rowErr))
        }
      }
      result.close()

      // 兜底覆盖：合并日志中尚未入库的对话——永远写不进数据库的对话也保持可见
      const journalled = this.readPendingJournals()
      if (journalled.length > 0) {
        for (let i = 0; i < journalled.length; i++) {
          const jc = journalled[i]
          const idx = convs.findIndex((c: Conversation): boolean => c.id === jc.id)
          if (idx >= 0) {
            if (jc.updatedAt > convs[idx].updatedAt) {
              convs[idx] = jc
            }
          } else {
            convs.push(jc)
          }
        }
        convs.sort((a: Conversation, b: Conversation): number => b.updatedAt - a.updatedAt)
      }
      return convs
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'loadConversations failed: %{public}s', JSON.stringify(err))
      // 查询异常时日志兜底的对话仍需返回，绝不静默清空列表
      return this.readPendingJournals()
    }
  }

  /** 旧版本曾把 AI 标识烤入消息 content（污染模型上下文），加载时统一剥离 */
  private stripLegacyDisclaimer(messages: Message[]): Message[] {
    for (let i = 0; i < messages.length; i++) {
      if (messages[i].role === 'assistant' && messages[i].content.includes(AI_DISCLAIMER_TEXT)) {
        messages[i].content = stripAiDisclaimer(messages[i].content)
      }
    }
    return messages
  }

  /** 加载活跃对话（排除回收站中的对话） */
  async loadActiveConversations(): Promise<Conversation[]> {
    const all = await this.loadConversations()
    return all.filter(c => !c.isDeleted)
  }

  /** 加载回收站对话 */
  async loadRecycleBin(): Promise<Conversation[]> {
    const all = await this.loadConversations()
    return all.filter(c => c.isDeleted === true)
  }

  // ════════════ 记忆（Memories 表）════════════

  async saveMemories(memories: Memory[]): Promise<void> {
    const store = this.getStore()
    if (!store) return
    store.beginTransaction()
    try {
      await store.executeSql('DELETE FROM MEMORIES')
      for (const m of memories) {
        const date: string = new Date(m.updatedAt).toLocaleDateString()
        const vb: relationalStore.ValuesBucket = {
          'id': m.id,
          'content': m.content,
          'date': date,
          'created_at': m.createdAt,
          'updated_at': m.updatedAt
        }
        await store.insert('MEMORIES', vb)
      }
      store.commit()
    } catch (err) {
      store.rollBack()
      hilog.error(DOMAIN, TAG, 'saveMemories failed: %{public}s', JSON.stringify(err))
      return
    }
    // 主动推送变更到云端（事务提交后）
    syncService.pushMemories().catch((err: Object) => {
      hilog.error(DOMAIN, TAG, 'Push memories failed: %{public}s', JSON.stringify(err))
    })
  }

  async loadMemories(): Promise<Memory[]> {
    const store = this.getStore()
    if (!store) return []
    try {
      const pred = new relationalStore.RdbPredicates('MEMORIES')
      pred.orderByDesc('created_at')
      const result = await store.query(pred)
      const memories: Memory[] = []
      while (result.goToNextRow()) {
        memories.push({
          id: result.getString(result.getColumnIndex('id'))!,
          content: result.getString(result.getColumnIndex('content')) ?? '',
          createdAt: result.getLong(result.getColumnIndex('created_at')),
          updatedAt: result.getLong(result.getColumnIndex('updated_at'))
        })
      }
      result.close()
      return memories
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'loadMemories failed: %{public}s', JSON.stringify(err))
      return []
    }
  }

  // ════════════ API 配置（APICONFIGS 表 - 管理页多配置）════════════

  async saveApiConfigs(configs: ManagedApiConfig[]): Promise<void> {
    const store = this.getStore()
    if (!store) return
    store.beginTransaction()
    try {
      await store.executeSql('DELETE FROM APICONFIGS')
      for (const cfg of configs) {
        const vb: relationalStore.ValuesBucket = {
          'id': cfg.id,
          'name': cfg.name,
          'platform': cfg.platform,
          'base_url': cfg.baseUrl,
          'api_key': cfg.apiKey,
          'created_at': cfg.createdAt
        }
        await store.insert('APICONFIGS', vb)
      }
      // 清理孤儿模型条目（所属配置已被删除）
      await store.executeSql(
        'DELETE FROM APIMODELS WHERE config_id NOT IN (SELECT id FROM APICONFIGS)')
      store.commit()
    } catch (err) {
      store.rollBack()
      hilog.error(DOMAIN, TAG, 'saveApiConfigs failed: %{public}s', JSON.stringify(err))
      return
    }
    // 主动推送变更到云端（事务提交后）
    syncService.pushApiConfigs().catch((err: Object) => {
      hilog.error(DOMAIN, TAG, 'Push API configs failed: %{public}s', JSON.stringify(err))
    })
  }

  async loadApiConfigs(): Promise<ManagedApiConfig[]> {
    const store = this.getStore()
    if (!store) return []
    try {
      const pred = new relationalStore.RdbPredicates('APICONFIGS')
      pred.orderByDesc('created_at')
      const result = await store.query(pred)
      const configs: ManagedApiConfig[] = []
      while (result.goToNextRow()) {
        configs.push({
          id: result.getString(result.getColumnIndex('id'))!,
          name: result.getString(result.getColumnIndex('name')) ?? '',
          platform: result.getString(result.getColumnIndex('platform')) ?? 'custom',
          baseUrl: result.getString(result.getColumnIndex('base_url')) ?? '',
          apiKey: result.getString(result.getColumnIndex('api_key')) ?? '',
          createdAt: result.getLong(result.getColumnIndex('created_at'))
        })
      }
      result.close()
      return configs
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'loadApiConfigs failed: %{public}s', JSON.stringify(err))
      return []
    }
  }

  // ════════════ 模型条目（APIMODELS 表 - 一配置多模型）════════════

  /**
   * 重写某配置下的全部模型条目（事务：删旧插新，sortOrder 按数组下标）
   */
  async saveApiModelsForConfig(configId: string, entries: ApiModelEntry[]): Promise<void> {
    const store = this.getStore()
    if (!store) return
    store.beginTransaction()
    try {
      const pred = new relationalStore.RdbPredicates('APIMODELS')
      pred.equalTo('config_id', configId)
      await store.delete(pred)
      for (let i = 0; i < entries.length; i++) {
        const e = entries[i]
        const vb: relationalStore.ValuesBucket = {
          'id': e.id,
          'config_id': e.configId,
          'model_id': e.modelId,
          'display_name': e.displayName,
          'sort_order': i,
          'created_at': e.createdAt
        }
        await store.insert('APIMODELS', vb)
      }
      store.commit()
    } catch (err) {
      store.rollBack()
      hilog.error(DOMAIN, TAG, 'saveApiModelsForConfig failed: %{public}s', JSON.stringify(err))
      return
    }
    syncService.pushApiModels().catch((err: Object) => {
      hilog.error(DOMAIN, TAG, 'Push API models failed: %{public}s', JSON.stringify(err))
    })
  }

  /**
   * 加载某配置下的模型条目（按 sort_order 升序）
   */
  async loadApiModels(configId: string): Promise<ApiModelEntry[]> {
    const store = this.getStore()
    if (!store) return []
    try {
      const pred = new relationalStore.RdbPredicates('APIMODELS')
      pred.equalTo('config_id', configId)
      pred.orderByAsc('sort_order')
      const result = await store.query(pred)
      const entries: ApiModelEntry[] = []
      while (result.goToNextRow()) {
        entries.push({
          id: result.getString(result.getColumnIndex('id'))!,
          configId: result.getString(result.getColumnIndex('config_id')) ?? '',
          modelId: result.getString(result.getColumnIndex('model_id')) ?? '',
          displayName: result.getString(result.getColumnIndex('display_name')) ?? '',
          sortOrder: this.safeGetLong(result, 'sort_order', 0),
          createdAt: this.safeGetLong(result, 'created_at', 0)
        })
      }
      result.close()
      return entries
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'loadApiModels failed: %{public}s', JSON.stringify(err))
      return []
    }
  }

  /**
   * 加载全部模型条目（管理页展示用，按 config_id、sort_order 排序）
   */
  async loadAllApiModels(): Promise<ApiModelEntry[]> {
    const store = this.getStore()
    if (!store) return []
    try {
      const pred = new relationalStore.RdbPredicates('APIMODELS')
      pred.orderByAsc('config_id')
      pred.orderByAsc('sort_order')
      const result = await store.query(pred)
      const entries: ApiModelEntry[] = []
      while (result.goToNextRow()) {
        entries.push({
          id: result.getString(result.getColumnIndex('id'))!,
          configId: result.getString(result.getColumnIndex('config_id')) ?? '',
          modelId: result.getString(result.getColumnIndex('model_id')) ?? '',
          displayName: result.getString(result.getColumnIndex('display_name')) ?? '',
          sortOrder: this.safeGetLong(result, 'sort_order', 0),
          createdAt: this.safeGetLong(result, 'created_at', 0)
        })
      }
      result.close()
      return entries
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'loadAllApiModels failed: %{public}s', JSON.stringify(err))
      return []
    }
  }

  // ════════════ 激活配置 / 激活模型（SETTINGS 键）════════════

  async getActiveConfigId(): Promise<string> {
    return await this.getString('active_config_id', '')
  }

  async setActiveConfigId(id: string): Promise<void> {
    await this.setString('active_config_id', id)
  }

  async getActiveModelEntryId(): Promise<string> {
    return await this.getString('active_model_entry_id', '')
  }

  async setActiveModelEntryId(id: string): Promise<void> {
    await this.setString('active_model_entry_id', id)
  }

  /**
   * 加载激活配置上下文：激活配置 + 其模型列表 + 激活模型
   * 激活键缺失时回退：最早创建的配置 + 其 sort_order 最小的模型
   */
  async loadActiveApiContext(): Promise<ActiveApiContext> {
    const configs = await this.loadApiConfigs()
    if (configs.length === 0) {
      return { config: null, models: [], activeModel: null }
    }
    // loadApiConfigs 按 created_at 降序，数组末位即最早创建
    let config: ManagedApiConfig = configs[configs.length - 1]
    const wantedConfigId = await this.getActiveConfigId()
    if (wantedConfigId.length > 0) {
      const found = configs.find(c => c.id === wantedConfigId)
      if (found) config = found
    }
    const models = await this.loadApiModels(config.id)
    if (models.length === 0) {
      return { config: config, models: [], activeModel: null }
    }
    let activeModel: ApiModelEntry = models[0]
    const wantedModelId = await this.getActiveModelEntryId()
    if (wantedModelId.length > 0) {
      const found = models.find(m => m.id === wantedModelId)
      if (found) activeModel = found
    }
    return { config: config, models: models, activeModel: activeModel }
  }

  // ════════════ 单 API 配置（兼容旧 Settings 表，仅保留读取兼容）════════════

  async saveApiConfig(config: ApiConfig): Promise<void> {
    const store = this.getStore()
    if (!store) return
    try {
      // 1. 写入 SETTINGS 表（兼容旧版单配置读取）
      const pairs: Record<string, string> = {
        'providerId': config.providerId,
        'apiKey': config.apiKey,
        'customBaseUrl': config.customBaseUrl,
        'customModel': config.customModel,
        'selectedModel': config.selectedModel,
        'temperature': String(config.temperature),
        'maxTokens': String(config.maxTokens),
        'topP': String(config.topP)
      }
      const keys = Object.keys(pairs)
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i]
        const v = pairs[k]
        const vb: relationalStore.ValuesBucket = { 'key': k, 'value': v }
        await store.insert('SETTINGS', vb,
          relationalStore.ConflictResolution.ON_CONFLICT_REPLACE)
      }

      // 2. 同时写入 APICONFIGS 表（供 loadApiConfigs 检查，防止首次使用死循环）
      const baseUrl: string = config.providerId === 'custom'
        ? config.customBaseUrl
        : (config.providerId === 'deepseek' ? 'https://api.deepseek.com'
          : config.providerId === 'openai' ? 'https://api.openai.com' : config.customBaseUrl)
      const cfgVb: relationalStore.ValuesBucket = {
        'id': config.providerId + '_default',
        'name': config.providerId === 'deepseek' ? 'DeepSeek'
          : config.providerId === 'openai' ? 'OpenAI' : config.providerId,
        'platform': config.providerId,
        'base_url': baseUrl,
        'api_key': config.apiKey,
        'created_at': Date.now()
      }
      await store.insert('APICONFIGS', cfgVb,
        relationalStore.ConflictResolution.ON_CONFLICT_REPLACE)
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'saveApiConfig failed: %{public}s', JSON.stringify(err))
    }
  }

  async loadApiConfig(): Promise<ApiConfig | null> {
    const store = this.getStore()
    if (!store) return null
    try {
      const providerId = await this.getString('providerId', 'deepseek')
      if (!providerId) {
        return null
      }
      const config: ApiConfig = {
        providerId: providerId,
        apiKey: '',
        customBaseUrl: '',
        customModel: '',
        selectedModel: 'gpt-4o',
        temperature: 0.7,
        maxTokens: 393216,
        topP: 1,
        isConfigured: false
      }
      config.apiKey = await this.getString('apiKey', '')
      config.customBaseUrl = await this.getString('customBaseUrl', '')
      config.customModel = await this.getString('customModel', '')
      config.selectedModel = await this.getString('selectedModel', 'gpt-4o')
      config.temperature = parseFloat(await this.getString('temperature', '0.7'))
      config.maxTokens = parseInt(await this.getString('maxTokens', '393216'))
      config.topP = parseFloat(await this.getString('topP', '1'))
      return config
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'loadApiConfig failed: %{public}s', JSON.stringify(err))
      return null
    }
  }

  // ════════════ 启动标记 ════════════

  async hasLaunched(): Promise<boolean> {
    return await this.getBoolean(STORAGE_KEYS.HAS_LAUNCHED, false)
  }

  async setLaunched(): Promise<void> {
    await this.setBoolean(STORAGE_KEYS.HAS_LAUNCHED, true)
  }

  // ════════════ 主题 ════════════

  async saveThemeColor(color: string): Promise<void> {
    await this.setString(STORAGE_KEYS.THEME_COLOR, color)
  }

  async loadThemeColor(): Promise<string> {
    return await this.getString(STORAGE_KEYS.THEME_COLOR, '')
  }

  // ════════════ 记忆 ID 管理（兼容旧版） ════════════

  async saveMemoryId(id: string): Promise<void> {
    await this.setString('memory_id', id)
  }

  async loadMemoryId(): Promise<string> {
    return await this.getString('memory_id', '')
  }
}

export const storageService = new StorageService()
