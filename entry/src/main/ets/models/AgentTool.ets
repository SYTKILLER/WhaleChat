/**
 * Agent 工具模型 — 工具定义、调用信息与执行事件
 *
 * 设计参考 deepseek-harness (dsh) 的 tool 层约定：
 * - 工具 schema 面向模型（OpenAI function 格式），只保留必要参数；
 *   结果条数、截断长度等上限归应用侧控制，不进 schema
 * - ToolEvent 仅持久化公开元数据（查询词/URL/来源列表），
 *   不保存工具原始输出全文（体量大且可再生）
 */

/** 工具参数 schema（覆盖 string / integer / enum 的最小子集） */
export interface ToolParamSchema {
  type: string
  description?: string
  enum?: string[]
}

/** 工具参数集定义（JSON Schema object） */
export interface ToolParams {
  type: string
  properties: Record<string, ToolParamSchema>
  required: string[]
}

/** 工具函数定义（OpenAI function calling 格式） */
export interface ToolFunctionDef {
  name: string
  description: string
  parameters: ToolParams
}

/** 完整工具定义（请求体 tools 数组元素） */
export interface ToolDefinition {
  type: string
  function: ToolFunctionDef
}

/** 模型发起的一次工具调用（流式分片累积后的完整形态） */
export interface ToolCallInfo {
  /** 调用 ID（回填 role:'tool' 消息时对齐 tool_call_id） */
  id: string
  /** 工具名 */
  name: string
  /** 原始 JSON 参数串 */
  arguments: string
}

/** 引用来源（搜索结果元数据，随消息持久化并驱动来源卡片） */
export interface SourceRef {
  title: string
  url: string
  snippet: string
  date: string
}

/** 工具执行事件（持久化到 Message.toolEvents，驱动状态卡与来源卡片） */
export interface ToolEvent {
  /** 工具名：web_search | fetch_page */
  tool: string
  /** 输入摘要：搜索词或目标 URL */
  input: string
  /** 来源列表（web_search 成功时） */
  sources?: SourceRef[]
  /** 来源是否被截断（web_search） */
  truncated?: boolean
  /** 是否执行成功 */
  ok: boolean
  /** 失败原因（ok=false 时） */
  error?: string
  /** 耗时毫秒 */
  durationMs: number
}

/** 工具执行结果（event 持久化，resultText 仅当轮回填给模型、不落库） */
export interface ToolExecution {
  event: ToolEvent
  resultText: string
}

/** 工具名常量 */
export const TOOL_WEB_SEARCH: string = 'web_search'
export const TOOL_FETCH_PAGE: string = 'fetch_page'

/** web_search 参数 schema 组件（显式声明，避免匿名嵌套字面量） */
const SEARCH_QUERY_PARAM: ToolParamSchema = {
  type: 'string',
  description: '搜索关键词，使用与用户问题匹配的语言'
}

const SEARCH_PARAMS: ToolParams = {
  type: 'object',
  properties: { 'query': SEARCH_QUERY_PARAM },
  required: ['query']
}

const SEARCH_FUNCTION: ToolFunctionDef = {
  name: TOOL_WEB_SEARCH,
  description: '搜索互联网获取实时信息。适用于新闻、天气、价格等时效性问题，以及你不确定或超出知识截止日期的事实。',
  parameters: SEARCH_PARAMS
}

const WEB_SEARCH_DEF: ToolDefinition = {
  type: 'function',
  function: SEARCH_FUNCTION
}

/** fetch_page 参数 schema 组件 */
const FETCH_URL_PARAM: ToolParamSchema = {
  type: 'string',
  description: '要读取的完整 http(s) 网页地址'
}

const FETCH_PARAMS: ToolParams = {
  type: 'object',
  properties: { 'url': FETCH_URL_PARAM },
  required: ['url']
}

const FETCH_FUNCTION: ToolFunctionDef = {
  name: TOOL_FETCH_PAGE,
  description: '读取指定网页的正文全文（转为纯文本）。当搜索结果摘要不足以回答，或用户给出具体链接时使用。',
  parameters: FETCH_PARAMS
}

const FETCH_PAGE_DEF: ToolDefinition = {
  type: 'function',
  function: FETCH_FUNCTION
}

/**
 * 构建 Agent 工具集（web_search + fetch_page 成对，对齐 dsh 的 web 工具设计）
 */
export function buildAgentTools(): ToolDefinition[] {
  return [WEB_SEARCH_DEF, FETCH_PAGE_DEF]
}

/** 来源去重合并（来源卡片渲染用）：按 URL 去重，保留首次出现顺序 */
export function mergeSources(events: ToolEvent[]): SourceRef[] {
  const seen: string[] = []
  const merged: SourceRef[] = []
  for (let i = 0; i < events.length; i++) {
    const sources = events[i].sources ?? []
    for (let j = 0; j < sources.length; j++) {
      const s = sources[j]
      if (seen.indexOf(s.url) < 0) {
        seen.push(s.url)
        merged.push(s)
      }
    }
  }
  return merged
}
