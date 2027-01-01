/**
 * SearchConfigPage — 搜索服务配置页
 *
 * 配置联网搜索 provider（首期 Tavily，用户自有 API Key）与可选的
 * Jina Reader Key（提升网页阅读速率）。配置存 SETTINGS KV 表，
 * 供 SearchService / PageReaderService 读取；不新建数据库表。
 *
 * 隐私说明：开启联网搜索后，搜索关键词将发送至用户配置的搜索服务商。
 */
import { router, promptAction } from '@kit.ArkUI'
import { storageService } from '../services/StorageService'
import { searchService, SEARCH_PROVIDER_TAVILY } from '../services/SearchService'
import { STORAGE_KEYS } from '../common/Constants'
import { LucideIcon, LucideIcons } from '../components/LucideIcon'

@Entry
@Component
struct SearchConfigPage {
  @State tavilyKey: string = ''
  @State jinaKey: string = ''
  @State testing: boolean = false
  @StorageLink('themeColor') themeColor: string = '#007DFF'
  @StorageLink('currentColorMode') currentColorMode: number = 0

  aboutToAppear(): void {
    this.loadConfig()
  }

  private async loadConfig(): Promise<void> {
    await storageService.init(getContext(this))
    this.tavilyKey = await storageService.getString(STORAGE_KEYS.TAVILY_API_KEY, '')
    this.jinaKey = await storageService.getString(STORAGE_KEYS.JINA_API_KEY, '')
  }

  private async saveConfig(): Promise<boolean> {
    await storageService.init(getContext(this))
    await storageService.setString(STORAGE_KEYS.SEARCH_PROVIDER, SEARCH_PROVIDER_TAVILY)
    await storageService.setString(STORAGE_KEYS.TAVILY_API_KEY, this.tavilyKey.trim())
    await storageService.setString(STORAGE_KEYS.JINA_API_KEY, this.jinaKey.trim())
    return true
  }

  private async onSave(): Promise<void> {
    await this.saveConfig()
    promptAction.showToast({ message: '已保存', duration: 1500 })
  }

  /** 测试连接：先保存再真实调用一次搜索 */
  private async onTest(): Promise<void> {
    if (this.tavilyKey.trim().length === 0) {
      promptAction.showToast({ message: '请先填写 Tavily API Key', duration: 2000 })
      return
    }
    this.testing = true
    try {
      await this.saveConfig()
      const resp = await searchService.search('HarmonyOS', 3)
      promptAction.showToast({ message: '连接成功，返回 ' + resp.sources.length.toString() + ' 条结果', duration: 2000 })
    } catch (err) {
      const message = err instanceof Error ? err.message : '连接失败'
      promptAction.showToast({ message: '连接失败: ' + message, duration: 3000 })
    }
    this.testing = false
  }

  build() {
    Column() {
      // 顶部标题栏（同 MemoryPage 子页面结构约定）
      Row() {
        Button() {
          LucideIcon({ icon: LucideIcons.ARROW_LEFT, color: this.currentColorMode === 1 ? '#333333' : '#CCCCCC', iconSize: 22 })
        }
        .width(36).height(36).backgroundColor('#00000000')
        .onClick(() => { router.back() })

        Text('搜索服务配置')
          .fontSize(19).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1).textAlign(TextAlign.Center)

        Column().width(36)
      }
      .width('100%').height(96).padding({ left: 8, right: 8, top: 40 })
      .backgroundColor(this.currentColorMode === 1 ?
        'rgba(250, 250, 250, 0.75)' : 'rgba(34, 34, 34, 0.75)')
      .backgroundBlurStyle(BlurStyle.Regular)
      .borderWidth({ bottom: 0.5 })
      .borderColor(this.currentColorMode === 1 ? '#E0E0E0' : '#444444')

      Scroll() {
        Column() {
          // 功能说明
          Column() {
            Text('联网搜索')
              .fontSize(16).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .width('100%')
            Text('开启后，对话中 AI 可搜索实时网页信息并标注引用来源。搜索关键词将发送至你配置的搜索服务商。')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
              .margin({ top: 6 })
          }
          .width('100%')
          .padding(14)
          .borderRadius(12)
          .backgroundColor(this.currentColorMode === 1 ? '#F5F5F5' : '#2A2A2A')
          .alignItems(HorizontalAlign.Start)

          // 获取指引
          Column() {
            Text('获取 Tavily API Key（免费额度：每月 1000 次）')
              .fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .width('100%')
            Text('1. 访问 tavily.com 注册账号\n2. 在控制台创建 API Key\n3. 粘贴到下方输入框并保存')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
              .margin({ top: 6 })
          }
          .width('100%')
          .padding(14)
          .borderRadius(12)
          .backgroundColor(this.currentColorMode === 1 ? '#F5F5F5' : '#2A2A2A')
          .alignItems(HorizontalAlign.Start)
          .margin({ top: 12 })

          // Tavily API Key
          Text('Tavily API Key')
            .fontSize(14).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .width('100%')
            .margin({ top: 20, bottom: 6 })
          TextInput({ text: this.tavilyKey, placeholder: 'tvly-...' })
            .fontSize(14)
            .width('100%')
            .height(44)
            .backgroundColor(this.currentColorMode === 1 ? '#F5F5F5' : '#333333')
            .borderRadius(8)
            .padding({ left: 12, right: 12 })
            .onChange((value: string) => { this.tavilyKey = value })

          // Jina Reader API Key（可选）
          Text('Jina Reader API Key（可选）')
            .fontSize(14).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .width('100%')
            .margin({ top: 16, bottom: 6 })
          TextInput({ text: this.jinaKey, placeholder: 'jina_...（留空则以匿名限额使用网页阅读）' })
            .fontSize(14)
            .width('100%')
            .height(44)
            .backgroundColor(this.currentColorMode === 1 ? '#F5F5F5' : '#333333')
            .borderRadius(8)
            .padding({ left: 12, right: 12 })
            .onChange((value: string) => { this.jinaKey = value })
          Text('网页阅读（fetch_page 工具）默认经由 r.jina.ai 获取正文，失败时自动降级为直连抓取；配置 Key 可提升速率上限。')
            .fontSize(12)
            .fontColor($r('app.color.text_hint'))
            .width('100%')
            .margin({ top: 6 })

          // 操作按钮
          Row() {
            Button('保存')
              .fontSize(14)
              .layoutWeight(1)
              .height(40)
              .backgroundColor(this.themeColor)
              .fontColor(Color.White)
              .borderRadius(10)
              .onClick(() => { this.onSave() })

            Column().width(12)

            Button() {
              if (this.testing) {
                LoadingProgress().width(18).height(18).color(Color.White)
              } else {
                Text('测试连接').fontSize(14)
              }
            }
            .layoutWeight(1)
            .height(40)
            .backgroundColor(this.currentColorMode === 1 ? '#E8E8E8' : '#3C3C3C')
            .fontColor(this.currentColorMode === 1 ? '#333333' : '#EEEEEE')
            .borderRadius(10)
            .enabled(!this.testing)
            .onClick(() => { this.onTest() })
          }
          .width('100%')
          .margin({ top: 24 })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 16, bottom: 40 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.currentColorMode === 1 ? '#FFFFFF' : '#1A1A1A')
  }
}
