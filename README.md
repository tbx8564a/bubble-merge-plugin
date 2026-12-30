# 消息合并分组圆角气泡插件（正式版 v1.4）

目标：微信气泡改成 Muse App 形状——连发消息按单条/第一条/中间/最后一条，
靠头像侧圆角大小不同；发送/接收气泡颜色可自定义（默认发送黑、接收白）。
环境：微信 8.0.81，LCSign 注入 arm64 dylib，非越狱。
硬要求：轻量化，手机不能发热。

## v1.4 做什么
- 只处理文本气泡（TextMessageCellView）。图片/语音/分享卡片不动，
  避免误伤内容图，后续版本再跟随。
- 分组圆角：大 20.5pt / 小 4.5pt（v1.3 按 Muse 截图逐像素拟合）。
- 分组判断（v1.4）：只看 tableView 相邻行——相邻行是同侧 TextMessageCellView
  （容器中心定发送/接收）且中间无 ChatTimeCellView 时间分隔即同组，
  第一/中间/最后按上下邻居定；头像信号不作必要条件
  （关主题盒子消息合并时每条都有头像，旧判法全胶囊失效，2026-12-30 实测）。
  屏外邻居 cellForRow 只读可见、拿不到该侧视为断开，滚动进来后邻居修正重跑纠正；
  群聊昵称标签出现视为组头。
- 不纵向扩展气泡（v1.2 扩展 5pt 会让连发气泡重叠，已取消，kBMExpandY=0）。
  单条四角全大（胶囊）；连发第一条靠头像下边角小、中间条靠头像上下都小、
  最后一条靠头像上边角小，其余角大圆角（v1.3 截图拟合）。
- 气泡改色：隐藏原背景图（含小尾巴），容器底色改色 + mask 圆角；
  文字色按底色亮度自动黑/白。深色模式默认接收气泡深灰。
- 设置入口：「我/设置」页顶部「气泡颜色」按钮行（v0.6 去掉三指长按），
  点开自绘调色页（v1.1 替换系统色盘）：顶部取消/标题/确认，
  「我发送/对方发送」+「亮色模式/深色模式」两个分段四项一页切换，
  Hex 输入 + 当前色圆点、饱和度/明度色板 + 色相条、R/G/B/A 滑杆带数值框
  （A 为透明度百分比）、预设色圆点、恢复默认，
  底部 3 条连发气泡预览实时随调色变。
  四项草稿确认才一起保存、取消不保存，存 NSUserDefaults，保存后立即刷新。
- 轻量化：无轮询无定时器，只在 cell layout 时处理；
  状态缓存（尺寸/位置/方向/颜色版本没变就跳过）；
  mask 路径缓存；日志默认关、不写文件。
- 不崩：微信类全部动态查找，找不到跳过；识别不了的容器原样不动；
  hook 前校验方法不是 UIView/UIViewController 的原生实现，
  避免波及所有视图/页面。

## 探针实测依据（v0.1 日志，2026-12-30）
- 类全存在：BaseMsgContentViewController、MMTableView、ChatTableViewCell、
  TextMessageCellView < CommonMessageCellView < BaseMessageCellView、
  CMessageWrap 等。
- 气泡容器：TextMessageCellView 内普通 UIView（接收 x≈62、发送靠右），
  内含 YYAsyncImageView（背景图带尾巴）、RichTextView、UILabel。
- 头像 MMHeadImageView 接收 x=12 / 发送 x=364；时间分隔是独立 ChatTimeCellView。
  注意：连发隐藏头像是主题盒子消息合并的效果，关合并时每条都有头像，
  分组判断不能依赖头像（v1.4 已改只看相邻行）。

## 编译（GitHub Actions 云端 Mac）
推送后 Actions 自动跑 Build dylib（macos-15 runner），
Artifacts 下载 BubbleMerge，解压得到 BubbleMerge.dylib。
（v0.6 起产物改名；workflow 文件 GitHub App 无权改，需浏览器改 artifact 名/路径，本地副本已改好。）

## 注入
1. 把 dylib 传到手机，LCSign 导入微信插件列表，LoadControl 开启。
2. 杀掉微信重开，进聊天看文本气泡形状和颜色。
3. 改色：「我/设置」页顶部「气泡颜色」按钮。

## 未验证项（需真机确认）
- v1.4 分组只看相邻行未真机验证：关主题盒子合并时连发是否正确合并、
  屏外邻居断开后滚动纠正是否及时、群聊多人同侧连发靠昵称标签断开是否够。
- 自绘调色页未真机验证：色板/色相条拖动、Hex 与 RGBA 数值输入、透明度 A 的实际效果、预览气泡布局、页面滚动与键盘遮挡。
- RichTextView 是否吃 setTextColor（富文本可能自带颜色；
  若发送黑气泡上文字仍是黑色看不清，就是这里没生效）。
- TextMessageCellView 的 layoutSubviews 是否为微信自有实现
  （若只是 UIView 原生实现，本版会主动不 hook，气泡不会变样，
  需换 hook 点）。
- 设置入口类名匹配（Setting/More/Profile）未真机验证：若「我/设置」页
  没出现按钮，看 BubbleMerge.log 的 vc seen / settings button added 行定位真实类名。
- 与图片/语音等非文本消息相邻时一律断组（非文本气泡不跟随分组，后续再做）。
- 与主题盒子/锤子助手/WeChatStyle 等现有插件叠加时的冲突
  （建议先关掉其他气泡类插件再测本版）。
- 长按菜单、引用回复、转发等交互是否受 mask 影响。

## 下一步
- 真机验证后修文字色/分组边界。
- 语音、图片、分享卡片气泡跟随分组圆角。
- 圆角大小设置。
