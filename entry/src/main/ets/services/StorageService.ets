/**
 * 存储服务 — Cloud Kit RdbStore CRUD
 *
 * 使用 RdbStore（Cloud Kit 端云同步）替代 Preferences。
 * 数据库初始化由 DatabaseHelper 在 EntryAbility 中完成，
 * 本服务仅提供业务 CRUD 接口。
 */

import { relationalStore } from '@kit.ArkData'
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

class StorageService {
  private initPromise: Promise<void> | null = null

  /** 等待数据库就绪（阻塞直到 dbHelper.init 完成） */
  async init(_context?: Context): Promise<void> {
    if (this.initPromise) return this.initPromise
    this.initPromise = dbHelper.waitForReady()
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

  async saveConversations(convs: Conversation[]): Promise<void> {
    const store = this.getStore()
    if (!store) return
    store.beginTransaction()
    try {
      // 全量替换：删除旧数据 → 批量插入（事务包裹）
      await store.executeSql('DELETE FROM CONVERSATIONS')
      for (const c of convs) {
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
        await store.insert('CONVERSATIONS', vb)
        if (c.isDeleted) {
          hilog.info(DOMAIN, TAG, 'Saving deleted conv: id=%{public}s, is_deleted=1', c.id)
        }
      }
      store.commit()
    } catch (err) {
      store.rollBack()
      hilog.error(DOMAIN, TAG, 'saveConversations failed: %{public}s', JSON.stringify(err))
      return
    }
    // 主动推送变更到云端（事务提交后）
    syncService.pushConversations().then(() => {
      hilog.info(DOMAIN, TAG, 'Push conversations OK')
    }).catch((err: Error) => {
      hilog.error(DOMAIN, TAG, 'Push conversations failed: %{public}s', JSON.stringify(err))
    })
  }

  async loadConversations(): Promise<Conversation[]> {
    const store = this.getStore()
    if (!store) return []
    try {
      const pred = new relationalStore.RdbPredicates('CONVERSATIONS')
      pred.orderByDesc('updated_at')
      const result = await store.query(pred)
      const convs: Conversation[] = []
      while (result.goToNextRow()) {
        const msgJson = result.getString(result.getColumnIndex('messages'))
        convs.push({
          id: result.getString(result.getColumnIndex('id'))!,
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
      }
      result.close()
      return convs
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'loadConversations failed: %{public}s', JSON.stringify(err))
      return []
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
