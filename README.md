# 消息合并分组圆角气泡插件（正式版 v0.5）

目标：微信气泡改成 Muse App 形状——连发消息按单条/第一条/中间/最后一条，
靠头像侧圆角大小不同；发送/接收气泡颜色可自定义（默认发送黑、接收白）。
环境：微信 8.0.81，LCSign 注入 arm64 dylib，非越狱。
硬要求：轻量化，手机不能发热。

## v0.5 做什么
- 只处理文本气泡（TextMessageCellView）。图片/语音/分享卡片不动，
  避免误伤内容图，后续版本再跟随。
- 分组圆角：大 20pt / 小 6pt。
  单条靠头像下角小；连发第一条下角小、中间条上下都小、
  最后一条上角小下角大；其余角大圆角。
- 气泡改色：隐藏原背景图（含小尾巴），容器底色改色 + mask 圆角；
  文字色按底色亮度自动黑/白。深色模式默认接收气泡深灰。
- 设置入口：聊天页**三指长按**，一级选白天发送/白天接收/夜晚发送/夜晚接收，二级选颜色，四项独立保存，当前模式立即刷新
  （预设：黑/白/微信绿/蓝/粉/灰，或恢复默认），存 NSUserDefaults。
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
- 头像 MMHeadImageView 接收 x=12 / 发送 x=364，连发只有最后一 条有头像；
  时间分隔是独立 ChatTimeCellView。分组判断据此设计。

## 编译（GitHub Actions 云端 Mac）
推送后 Actions 自动跑 Build dylib（macos-15 runner），
Artifacts 下载 BubbleMergeProbe，解压得到 .dylib。
（产物名沿用探针版 BubbleMergeProbe.dylib，避免改 workflow。）

## 注入
1. 把 dylib 传到手机，LCSign 导入微信插件列表，LoadControl 开启。
2. 杀掉微信重开，进聊天看文本气泡形状和颜色。
3. 改色：聊天页三指长按。

## 未验证项（需真机确认）
- RichTextView 是否吃 setTextColor（富文本可能自带颜色；
  若发送黑气泡上文字仍是黑色看不清，就是这里没生效）。
- TextMessageCellView 的 layoutSubviews 是否为微信自有实现
  （若只是 UIView 原生实现，本版会主动不 hook，气泡不会变样，
  需换 hook 点）。
- BaseMsgContentViewController 的 viewDidLoad 同理，
  若未重写则三指长按设置入口不生效（默认黑白仍可用）。
- 分组判断在群聊多人连发、屏外邻居、关头像设置下的准确性。
- 与主题盒子/锤子助手/WeChatStyle 等现有插件叠加时的冲突
  （建议先关掉其他气泡类插件再测本版）。
- 长按菜单、引用回复、转发等交互是否受 mask 影响。

## 下一步
- 真机验证后修文字色/分组边界。
- 语音、图片、分享卡片气泡跟随分组圆角。
- 更多颜色（自定义色值）与圆角大小设置。
