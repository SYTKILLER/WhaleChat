/**
 * 搜索服务 — 可插拔搜索 provider seam
 *
 * 设计参考 deepseek-harness (dsh) 的 web 能力分层：
 * - 本类是工具执行层之下的 provider 选择与执行入口
 * - 结果条数/摘要截断等上限归应用侧控制，不进模型 schema
 * - provider 失败抛出带原因的 Error（Agent 层转为结构化错误回填给模型）
 *
 * 首期内置 Tavily（用户自有 API Key，免费额度 1000 次/月）；
 * 接口保持可插拔，后续 provider（DeepSeek 内置搜索、博查等）零改动接入。
 */

import { http } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { SourceRef } from '../models/AgentTool'
import { storageService } from './StorageService'
import { STORAGE_KEYS } from '../common/Constants'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN = 0x0002
const TAG = 'SearchService'

/** 单次搜索返回条数上限 */
export const SEARCH_MAX_RESULTS: number = 6
/** 单条摘要截断长度 */
const SNIPPET_MAX_CHARS: number = 400
/** 搜索请求超时（毫秒） */
const SEARCH_TIMEOUT_MS: number = 20000

/** 搜索 provider 标识（当前仅 Tavily） */
export const SEARCH_PROVIDER_TAVILY: string = 'tavily'

/** 搜索结果（sources 为结构化来源，truncated 标记结果被截断） */
export interface SearchResponse {
  sources: SourceRef[]
  truncated: boolean
}

// ── Tavily API DTO（显式 interface，禁止匿名对象/括号访问）──

interface TavilySearchBody {
  query: string
  max_results: number
  search_depth: string
  include_answer: boolean
}

interface TavilyResult {
  title?: string
  url?: string
  content?: string
  published_date?: string
}

interface TavilySearchResponse {
  results?: TavilyResult[]
}

class SearchService {
  /**
   * 是否已配置可用的搜索 provider（供 UI 引导判断）
   */
  async isConfigured(): Promise<boolean> {
    const provider = await storageService.getString(STORAGE_KEYS.SEARCH_PROVIDER, '')
    if (provider !== SEARCH_PROVIDER_TAVILY) {
      return false
    }
    const key = await storageService.getString(STORAGE_KEYS.TAVILY_API_KEY, '')
    return key.trim().length > 0
  }

  /**
   * 执行一次搜索（provider 选择在执行时完成，语义对齐 dsh WebRuntime）
   *
   * @param query 搜索关键词
   * @param maxResults 结果条数上限
   * @throws Error 未配置 / 网络失败 / 非 2xx（带可读原因）
   */
  async search(query: string, maxResults: number): Promise<SearchResponse> {
    const provider = await storageService.getString(STORAGE_KEYS.SEARCH_PROVIDER, '')
    if (provider !== SEARCH_PROVIDER_TAVILY) {
      throw new Error('搜索服务未配置，请到「设置 → 搜索服务配置」完成配置')
    }
    const key = (await storageService.getString(STORAGE_KEYS.TAVILY_API_KEY, '')).trim()
    if (key.length === 0) {
      throw new Error('搜索服务 API Key 未配置')
    }
    return await this.searchTavily(query, maxResults, key)
  }

  /**
   * Tavily 搜索实现
   * POST https://api.tavily.com/search（Bearer 认证）
   */
  private async searchTavily(query: string, maxResults: number, apiKey: string): Promise<SearchResponse> {
    const body: TavilySearchBody = {
      query: query,
      max_results: maxResults,
      search_depth: 'basic',
      include_answer: false
    }
    const httpRequest = http.createHttp()
    try {
      const response = await httpRequest.request('https://api.tavily.com/search', {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer ' + apiKey
        },
        extraData: JSON.stringify(body),
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: SEARCH_TIMEOUT_MS,
        readTimeout: SEARCH_TIMEOUT_MS
      })
      httpRequest.destroy()

      if (response.responseCode !== 200) {
        const raw: string = this.responseToString(response.result)
        hilog.error(DOMAIN, TAG, 'Tavily search failed: %{public}d, %{public}s', response.responseCode, raw)
        throw new Error('搜索服务返回 ' + response.responseCode.toString() + '，请检查 API Key 或稍后重试')
      }
      const parsed = JSON.parse(this.responseToString(response.result)) as TavilySearchResponse
      const results: TavilyResult[] = parsed.results ?? []
      const sources: SourceRef[] = []
      let truncated = false
      for (let i = 0; i < results.length; i++) {
        if (sources.length >= maxResults) {
          truncated = true
          break
        }
        const r = results[i]
        const url = r.url ?? ''
        if (url.length === 0) {
          continue
        }
        sources.push({
          title: (r.title ?? '').trim(),
          url: url,
          snippet: this.truncateSnippet((r.content ?? '').trim()),
          date: (r.published_date ?? '').trim()
        })
      }
      hilog.info(DOMAIN, TAG, 'Tavily search ok: query=%{public}s, sources=%{public}d', query, sources.length)
      return { sources: sources, truncated: truncated }
    } catch (err) {
      httpRequest.destroy()
      if (err instanceof Error) {
        throw err
      }
      hilog.error(DOMAIN, TAG, 'Tavily search error: %{public}s', JSON.stringify(err))
      throw new Error('搜索网络请求失败，请检查网络连接')
    }
  }

  private truncateSnippet(text: string): string {
    if (text.length <= SNIPPET_MAX_CHARS) {
      return text
    }
    return text.substring(0, SNIPPET_MAX_CHARS) + '…'
  }

  private responseToString(result: string | Object | ArrayBuffer): string {
    if (typeof result === 'string') {
      return result
    }
    if (result instanceof ArrayBuffer) {
      const decoder = util.TextDecoder.create('utf-8')
      return decoder.decodeToString(new Uint8Array(result))
    }
    return JSON.stringify(result ?? '')
  }
}

/**
 * 将搜索结果格式化为回填给模型的文本块（dsh formatSearchOutput 风格）：
 * 编号列表 + URL + 日期 + 截断摘要，尾部附引用编号指令
 */
export function formatSearchResults(sources: SourceRef[], truncated: boolean): string {
  if (sources.length === 0) {
    return '未找到相关搜索结果。可尝试更换关键词，或基于已有知识回答并说明信息可能过时。'
  }
  const lines: string[] = []
  for (let i = 0; i < sources.length; i++) {
    const s = sources[i]
    let line = '[' + (i + 1).toString() + '] ' + s.title + '\nURL: ' + s.url
    if (s.date.length > 0) {
      line += '\n日期: ' + s.date
    }
    if (s.snippet.length > 0) {
      line += '\n摘要: ' + s.snippet
    }
    lines.push(line)
  }
  let text = lines.join('\n\n')
  if (truncated) {
    text += '\n\n（结果已按上限截断）'
  }
  text += '\n\n以上为实时搜索结果。回答时请以 [1]、[2] 等编号标注信息来源，与上述编号对应；搜索结果未覆盖的部分请基于已有知识回答并说明。'
  return text
}

/** 全局单例 */
export const searchService = new SearchService()
