/**
 * Agent 服务 — 工具调用循环编排
 *
 * 参考 dsh / zcode 的 agent loop 设计：
 * - 每轮流式请求携带工具集 → 无 tool_calls 即最终答案
 * - 有 tool_calls 则逐个执行（web_search / fetch_page），结果以 role:'tool'
 *   消息回填（tool_call_id 对齐），进入下一轮
 * - 轮次上限归应用侧控制；达上限后强制一轮无工具回答，避免无限循环
 * - 工具失败返回结构化错误文本（工具对模型保持可见，不静默消失）
 *
 * 跨轮回放策略：历史轮不回放 tool 协议消息，只回放最终 assistant 答案
 * （含引用编号）——避免消息 blob 膨胀与不同 provider 的协议兼容问题。
 */

import { apiService, ApiMessage, StreamCallbacks, SYSTEM_PROMPT } from './ApiService'
import { ChatEndpoint } from '../models/ApiConfig'
import { Message } from '../models/Message'
import { Memory, formatMemoriesAsPrompt } from '../models/Memory'
import { ToolCallInfo, ToolDefinition, ToolEvent, ToolExecution,
  TOOL_WEB_SEARCH, TOOL_FETCH_PAGE, buildAgentTools } from '../models/AgentTool'
import { searchService, formatSearchResults, SEARCH_MAX_RESULTS } from './SearchService'
import { pageReaderService, formatPageContent } from './PageReaderService'
import { stripAiDisclaimer } from '../common/Utils'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN = 0x0004
const TAG = 'AgentService'

/** 工具调用轮次上限（达上限后强制一轮无工具回答） */
const MAX_TOOL_ROUNDS: number = 3

/** 搜索工具使用指导（仅联网搜索开启时追加到 system） */
const SEARCH_GUIDE: string = '\n\n[联网搜索能力]\n你可以调用 web_search 搜索互联网实时信息，调用 fetch_page 读取网页全文。' +
  '遇到时效性问题（新闻、天气、价格、版本动态等）、不确定的事实或用户明确要求搜索时，先搜索再回答。' +
  '使用 web_search 后，请在回答中以 [1]、[2] 等编号标注引用，编号与搜索结果列表对应，并在结尾列出引用来源。' +
  '不要向用户暴露工具调用过程细节，直接呈现整合后的回答。'

/** 单轮请求的回调聚合 */
export interface AgentTurnCallbacks {
  onChunk: (content: string) => void
  onThinkingChunk: (thinking: string) => void
  /** 工具开始执行（驱动"正在搜索/读取网页"状态卡） */
  onToolStart: (tool: string, input: string) => void
  /** 工具执行结束（事件将随最终消息持久化） */
  onToolEnd: (event: ToolEvent) => void
  /** 下一轮开始前通知（UI 清空上一轮流式缓冲） */
  onRoundRestart?: () => void
  onTurnDone: (result: AgentTurnResult) => void
  onError: (error: string, toolEvents: ToolEvent[]) => void
}

/** 一轮对话的最终结果 */
export interface AgentTurnResult {
  content: string
  thinkingContent: string
  toolEvents: ToolEvent[]
}

/** 对话轮参数 */
export interface AgentTurnOptions {
  /** 是否开启联网搜索（false 时行为与既有 chatStream 完全一致） */
  searchEnabled: boolean
  deepThinking: boolean
  customPrompt: string
}

/** 单轮流式状态（闭包内累积） */
interface RoundState {
  content: string
  thinking: string
  toolCalls: ToolCallInfo[]
  sawToolCalls: boolean
  failed: boolean
  errorMessage: string
}

function newRoundState(): RoundState {
  return { content: '', thinking: '', toolCalls: [], sawToolCalls: false, failed: false, errorMessage: '' }
}

/** web_search 工具参数 */
interface WebSearchArgs {
  query?: string
}

/** fetch_page 工具参数 */
interface FetchPageArgs {
  url?: string
}

class AgentService {
  /**
   * 执行一轮对话
   *
   * searchEnabled=false 时直接走既有 chatStream（零行为变化）；
   * 开启时进入工具调用循环，最终统一在 onTurnDone / onError 收口。
   */
  async runTurn(
    endpoint: ChatEndpoint,
    messages: Message[],
    memories: Memory[],
    options: AgentTurnOptions,
    callbacks: AgentTurnCallbacks
  ): Promise<void> {
    if (!options.searchEnabled) {
      const turnEvents: ToolEvent[] = []
      apiService.chatStream(endpoint, messages, memories, options.deepThinking, options.customPrompt, {
        onChunk: (content: string): void => { callbacks.onChunk(content) },
        onThinkingChunk: (thinking: string): void => { callbacks.onThinkingChunk(thinking) },
        onDone: (content: string, thinking: string): void => {
          callbacks.onTurnDone({ content: content, thinkingContent: thinking, toolEvents: turnEvents })
        },
        onError: (error: string): void => { callbacks.onError(error, turnEvents) }
      })
      return
    }

    hilog.info(DOMAIN, TAG, 'Agent turn start (search enabled), model=%{public}s', endpoint.modelId)
    const toolEvents: ToolEvent[] = []
    const apiMessages: ApiMessage[] = this.buildBaseMessages(messages, memories, options.customPrompt)

    let round = 0
    while (round <= MAX_TOOL_ROUNDS) {
      const isForcedFinal: boolean = round === MAX_TOOL_ROUNDS
      if (isForcedFinal) {
        // 达轮次上限：追加提示并去掉工具集，强制直接回答
        apiMessages.push({ role: 'system', content: '工具调用轮次已达上限，请立即基于已有信息直接回答用户，不要再调用任何工具。' })
      }
      const tools: ToolDefinition[] | null = isForcedFinal ? null : buildAgentTools()
      const state: RoundState = newRoundState()

      let resolveRound: (() => void) | null = null
      const done = new Promise<void>((resolve) => {
        resolveRound = resolve
      })

      apiService.chatStreamRaw(endpoint, apiMessages, tools, options.deepThinking, {
        onChunk: (content: string): void => {
          state.content += content
          callbacks.onChunk(content)
        },
        onThinkingChunk: (thinking: string): void => {
          state.thinking += thinking
          callbacks.onThinkingChunk(thinking)
        },
        onToolCalls: (calls: ToolCallInfo[]): void => {
          state.toolCalls = calls
          state.sawToolCalls = true
        },
        onDone: (content: string, thinking: string): void => {
          if (resolveRound !== null) {
            resolveRound()
          }
        },
        onError: (error: string): void => {
          state.failed = true
          state.errorMessage = error
          if (resolveRound !== null) {
            resolveRound()
          }
        }
      })
      await done

      if (state.failed) {
        hilog.error(DOMAIN, TAG, 'Agent round %{public}d failed: %{public}s', round, state.errorMessage)
        callbacks.onError(state.errorMessage, toolEvents)
        return
      }

      if (!state.sawToolCalls || state.toolCalls.length === 0) {
        callbacks.onTurnDone({
          content: state.content,
          thinkingContent: state.thinking,
          toolEvents: toolEvents
        })
        return
      }

      // 回填 assistant(tool_calls) + tool 结果，进入下一轮
      hilog.info(DOMAIN, TAG, 'Agent round %{public}d: %{public}d tool calls', round, state.toolCalls.length)
      const assistantMsg: ApiMessage = { role: 'assistant', content: state.content }
      const apiCalls: ApiToolCallShape[] = []
      for (let i = 0; i < state.toolCalls.length; i++) {
        const call = state.toolCalls[i]
        apiCalls.push({
          id: call.id.length > 0 ? call.id : 'call_' + round.toString() + '_' + i.toString(),
          type: 'function',
          function: { name: call.name, arguments: call.arguments }
        })
      }
      assistantMsg.tool_calls = apiCalls
      apiMessages.push(assistantMsg)

      for (let i = 0; i < state.toolCalls.length; i++) {
        const call = state.toolCalls[i]
        const execution: ToolExecution = await this.executeTool(call, callbacks)
        toolEvents.push(execution.event)
        const toolMsg: ApiMessage = { role: 'tool', content: execution.resultText }
        toolMsg.tool_call_id = call.id.length > 0 ? call.id : 'call_' + round.toString() + '_' + i.toString()
        apiMessages.push(toolMsg)
      }

      round++
      if (callbacks.onRoundRestart !== undefined) {
        callbacks.onRoundRestart()
      }
    }
  }

  /**
   * 执行单个工具调用（onToolStart → 执行 → onToolEnd）
   * 任何失败都转为结构化 ToolExecution，不向上抛
   */
  private async executeTool(call: ToolCallInfo, callbacks: AgentTurnCallbacks): Promise<ToolExecution> {
    const start: number = Date.now()
    if (call.name === TOOL_WEB_SEARCH) {
      let query = ''
      try {
        const args = JSON.parse(call.arguments) as WebSearchArgs
        query = (args.query ?? '').trim()
      } catch (_) {
        query = ''
      }
      if (query.length === 0) {
        return this.failTool(TOOL_WEB_SEARCH, call.arguments, '缺少搜索关键词参数', start, callbacks)
      }
      callbacks.onToolStart(TOOL_WEB_SEARCH, query)
      try {
        const resp = await searchService.search(query, SEARCH_MAX_RESULTS)
        const event: ToolEvent = {
          tool: TOOL_WEB_SEARCH,
          input: query,
          sources: resp.sources,
          truncated: resp.truncated,
          ok: true,
          durationMs: Date.now() - start
        }
        callbacks.onToolEnd(event)
        return { event: event, resultText: formatSearchResults(resp.sources, resp.truncated) }
      } catch (err) {
        const message = err instanceof Error ? err.message : JSON.stringify(err)
        return this.failTool(TOOL_WEB_SEARCH, query, message, start, callbacks)
      }
    }

    if (call.name === TOOL_FETCH_PAGE) {
      let url = ''
      try {
        const args = JSON.parse(call.arguments) as FetchPageArgs
        url = (args.url ?? '').trim()
      } catch (_) {
        url = ''
      }
      if (url.length === 0) {
        return this.failTool(TOOL_FETCH_PAGE, call.arguments, '缺少网页地址参数', start, callbacks)
      }
      callbacks.onToolStart(TOOL_FETCH_PAGE, url)
      const result = await pageReaderService.fetchPage(url)
      const event: ToolEvent = {
        tool: TOOL_FETCH_PAGE,
        input: url,
        ok: result.ok,
        error: result.error,
        durationMs: Date.now() - start
      }
      callbacks.onToolEnd(event)
      return { event: event, resultText: formatPageContent(result) }
    }

    return this.failTool(call.name, call.arguments, '未知工具: ' + call.name, start, callbacks)
  }

  /** 工具失败统一收口：结构化事件 + 可读错误文本回填给模型 */
  private failTool(tool: string, input: string, message: string, start: number, callbacks: AgentTurnCallbacks): ToolExecution {
    const event: ToolEvent = {
      tool: tool,
      input: input,
      ok: false,
      error: message,
      durationMs: Date.now() - start
    }
    callbacks.onToolEnd(event)
    return { event: event, resultText: '工具执行失败：' + message + '。请告知用户工具执行未成功，不要编造结果。' }
  }

  /**
   * 构建 API 消息基础段（system + 历史消息），语义与 ApiService.buildRequestBody 对齐
   */
  private buildBaseMessages(messages: Message[], memories: Memory[], customPrompt: string): ApiMessage[] {
    let systemContent: string = customPrompt.length > 0 ? customPrompt : SYSTEM_PROMPT
    const memoriesPrompt: string = formatMemoriesAsPrompt(memories)
    if (memoriesPrompt.length > 0) {
      systemContent += memoriesPrompt
    }
    systemContent += SEARCH_GUIDE

    const apiMessages: ApiMessage[] = [
      { role: 'system', content: systemContent }
    ]
    for (let i = 0; i < messages.length; i++) {
      const msg: Message = messages[i]
      const apiMsg: ApiMessage = {
        role: msg.role,
        content: msg.role === 'assistant' ? stripAiDisclaimer(msg.content) : msg.content
      }
      if (msg.role === 'assistant' && msg.thinkingContent.length > 0) {
        apiMsg.reasoning_content = msg.thinkingContent
      }
      apiMessages.push(apiMsg)
    }
    return apiMessages
  }
}

/** ApiMessage.tool_calls 元素结构（回填 OpenAI function 格式） */
interface ApiToolCallShape {
  id: string
  type: string
  function: ToolCallFunctionShape
}

interface ToolCallFunctionShape {
  name: string
  arguments: string
}

/** 全局单例 */
export const agentService = new AgentService()
