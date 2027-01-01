/**
 * 网页阅读服务 — fetch_page 工具的执行层
 *
 * 主路径：Jina Reader（r.jina.ai，免 Key，返回已是 Markdown，零解析成本）
 * 降级路径：直连 GET + 本地 HTML 粗提取（去脚本/样式/标签、实体解码、空白折叠，零第三方依赖）
 *
 * 语义对齐 dsh web_fetch：非 2xx 响应是结果而非异常；输出总量受应用侧上限约束。
 */

import { http } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { storageService } from './StorageService'
import { STORAGE_KEYS } from '../common/Constants'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN = 0x0002
const TAG = 'PageReaderService'

/** 回填给模型的正文上限（字符） */
const FETCH_MAX_CHARS: number = 8000
/** 请求超时（毫秒） */
const FETCH_TIMEOUT_MS: number = 30000
/** Jina Reader 基础地址（免 Key 匿名可用，配置 Key 可提升速率） */
const JINA_READER_BASE: string = 'https://r.jina.ai/'

/** 网页抓取结果（ok=false 时 error 为可读原因） */
export interface PageFetchResult {
  ok: boolean
  url: string
  statusCode: number
  content: string
  truncated: boolean
  error?: string
}

class PageReaderService {
  /**
   * 读取一个网页（先 Jina Reader，失败降级直连提取）
   */
  async fetchPage(url: string): Promise<PageFetchResult> {
    const target: string = url.trim()
    if (!target.startsWith('http://') && !target.startsWith('https://')) {
      return { ok: false, url: target, statusCode: 0, content: '', truncated: false, error: '仅支持 http/https 链接' }
    }
    const viaJina: PageFetchResult = await this.tryJinaReader(target)
    if (viaJina.ok) {
      return viaJina
    }
    hilog.warn(DOMAIN, TAG, 'Jina reader failed, fallback to direct: %{public}s', viaJina.error ?? '')
    return await this.tryDirect(target)
  }

  /**
   * Jina Reader 路径：GET https://r.jina.ai/<url>
   * 配置了 Jina Key 时携带 Bearer 提升速率上限
   */
  private async tryJinaReader(url: string): Promise<PageFetchResult> {
    const header: Record<string, string> = {
      'Accept': 'text/plain',
      'User-Agent': 'WhaleChat-HarmonyOS/1.0'
    }
    const jinaKey = (await storageService.getString(STORAGE_KEYS.JINA_API_KEY, '')).trim()
    if (jinaKey.length > 0) {
      header['Authorization'] = 'Bearer ' + jinaKey
    }
    const httpRequest = http.createHttp()
    try {
      const response = await httpRequest.request(JINA_READER_BASE + url, {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: FETCH_TIMEOUT_MS,
        readTimeout: FETCH_TIMEOUT_MS
      })
      httpRequest.destroy()
      if (response.responseCode !== 200) {
        return {
          ok: false,
          url: url,
          statusCode: response.responseCode,
          content: '',
          truncated: false,
          error: 'Reader 返回 ' + response.responseCode.toString()
        }
      }
      const text: string = this.responseToString(response.result)
      return this.buildResult(url, response.responseCode, text)
    } catch (err) {
      httpRequest.destroy()
      return {
        ok: false,
        url: url,
        statusCode: 0,
        content: '',
        truncated: false,
        error: 'Reader 网络异常: ' + JSON.stringify(err)
      }
    }
  }

  /**
   * 降级路径：直连 GET + 本地 HTML 粗提取
   */
  private async tryDirect(url: string): Promise<PageFetchResult> {
    const httpRequest = http.createHttp()
    try {
      const response = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: {
          'User-Agent': 'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 WhaleChat/1.0',
          'Accept': 'text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.8'
        },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: FETCH_TIMEOUT_MS,
        readTimeout: FETCH_TIMEOUT_MS
      })
      httpRequest.destroy()
      if (response.responseCode !== 200) {
        // 非 2xx 是结果而非异常（dsh 语义）：返回可读描述
        return {
          ok: false,
          url: url,
          statusCode: response.responseCode,
          content: '',
          truncated: false,
          error: '网页返回状态码 ' + response.responseCode.toString()
        }
      }
      const raw: string = this.responseToString(response.result)
      return this.buildResult(url, response.responseCode, this.extractHtmlText(raw))
    } catch (err) {
      httpRequest.destroy()
      return {
        ok: false,
        url: url,
        statusCode: 0,
        content: '',
        truncated: false,
        error: '网页抓取网络异常: ' + JSON.stringify(err)
      }
    }
  }

  private buildResult(url: string, statusCode: number, text: string): PageFetchResult {
    const trimmed = text.trim()
    if (trimmed.length === 0) {
      return { ok: false, url: url, statusCode: statusCode, content: '', truncated: false, error: '网页内容为空' }
    }
    const truncated = trimmed.length > FETCH_MAX_CHARS
    return {
      ok: true,
      url: url,
      statusCode: statusCode,
      content: truncated ? trimmed.substring(0, FETCH_MAX_CHARS) : trimmed,
      truncated: truncated
    }
  }

  /**
   * HTML → 纯文本粗提取（零依赖）：去脚本/样式/注释，块级标签转行，
   * 常见实体解码，空白折叠
   */
  private extractHtmlText(html: string): string {
    let text = html
    text = text.replace(/<script[\s\S]*?<\/script>/gi, ' ')
    text = text.replace(/<style[\s\S]*?<\/style>/gi, ' ')
    text = text.replace(/<!--[\s\S]*?-->/g, ' ')
    text = text.replace(/<\/(p|div|li|h[1-6]|tr|section|article|header|footer)>/gi, '\n')
    text = text.replace(/<br\s*\/?>/gi, '\n')
    text = text.replace(/<[^>]+>/g, ' ')
    text = text.replace(/&amp;/g, '&')
      .replace(/&lt;/g, '<')
      .replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"')
      .replace(/&#39;/g, '\'')
      .replace(/&nbsp;/g, ' ')
    const lines = text.split('\n')
    const kept: string[] = []
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].replace(/[ \t\u00a0]+/g, ' ').trim()
      if (line.length > 0) {
        kept.push(line)
      }
    }
    return kept.join('\n')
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
 * 将网页抓取结果格式化为回填给模型的文本块
 */
export function formatPageContent(result: PageFetchResult): string {
  if (!result.ok) {
    return '网页读取失败：' + (result.error ?? '未知原因')
  }
  let text = '网页正文（' + result.url + '）：\n\n' + result.content
  if (result.truncated) {
    text += '\n\n（正文过长已截断）'
  }
  return text
}

/** 全局单例 */
export const pageReaderService = new PageReaderService()
