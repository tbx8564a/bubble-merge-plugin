# 气泡改色插件（v2.1）

目标：只改微信气泡颜色，不改形状、不做消息合并。
环境：微信 8.0.81，LCSign 注入 arm64 dylib，非越狱。
硬要求：轻量化，手机不能发热。单独插件，不要三指手势。

## v2.1 做什么
- 只处理文本气泡（TextMessageCellView）。图片/语音/分享卡片不动。
- 改色不改形：直接对气泡图染色。拿到 YYAsyncImageView 的 image 后
  生成纯色版（保留 alpha 通道形状含尾巴，RGB 全换目标色，
  保留原图 capInsets/resizingMode 九宫格拉伸），再设回 imageView。
  原生气泡图和锤子助手等 PNG 替换气泡图（ChatRoom_Bubble_Text_…）
  都走同一条路（v2.0 盖纯色层+mask 在图片气泡下实测没用，已删除；
  旧残留层会自动清掉、被隐藏的原图会恢复显示）。
  image 取不到时退而取 layer.contents 的图染色设回 contents
  （contentsScale/contentsCenter 不改）；两者都取不到原样不动，
  等下次 layout 再试。原图变化（新消息/复用/HL 高亮图/主题换图）
  会自动重新染色；已是目标色不重设。
  无分组圆角、无 mask 形状改变、无行高/间距改动。
- 四色独立：白天发送/白天接收/夜晚发送/夜晚接收，
  默认白天发送黑、接收白，夜晚发送黑、接收深灰。
  文字色按底色亮度自动黑/白，时间小字半透明跟随。
- 设置入口：「我/设置」页顶部「气泡颜色」按钮行，
  点开自绘调色页：顶部取消/标题/确认，
  「我发送/对方发送」+「亮色模式/深色模式」两个分段四项一页切换，
  Hex 输入 + 当前色圆点、饱和度/明度色板 + 色相条（RGB 色盘）、
  R/G/B/A 滑杆带数值框（A 为透明度百分比）、预设色圆点、恢复默认，
  底部预览接收左侧 2 条 + 发送右侧 2 条，颜色分别跟当前亮/暗模式下
  发送/接收草稿色实时变，文字色自动黑白。
  四项草稿确认才一起保存、取消不保存，存 NSUserDefaults，保存后立即刷新。
- 轻量化：无轮询无定时器，只在 cell layout 时检查气泡图是否已染色
  （已是目标色不重设）；染色结果按原图+颜色缓存，上限 32 张 FIFO 淘汰，
  同款气泡图只染一次。诊断日志只写启动/hook/首次染色几行
  到 Documents/BubbleMerge.log。
- 不崩：微信类全部动态查找，找不到跳过；识别不了的容器、
  背景图还没加载好的气泡原样不动，等下次 layout 再试。

## 探针实测依据（v0.1 日志，2026-12-30）
- 气泡容器：TextMessageCellView 内普通 UIView（接收 x≈62、发送靠右），
  内含 YYAsyncImageView（背景图带尾巴、宽比容器多 5pt）、RichTextView、UILabel。

## 编译（GitHub Actions 云端 Mac）
推送后 Actions 自动跑 Build dylib（macos-15 runner），
Artifacts 下载 BubbleMerge，解压得到 BubbleMerge.dylib。

## 注入
1. 把 dylib 传到手机，LCSign 导入微信插件列表，LoadControl 开启。
2. 杀掉微信重开，进聊天看气泡颜色（形状应与原生一致）。
3. 改色：「我/设置」页顶部「气泡颜色」按钮。

## 未验证项（需真机确认）
- YYAsyncImageView 是否暴露 image / setImage:、异步加载完成时机：
  image 取不到会退 layer.contents 染色；两者都取不到本版不动气泡，
  等下次 layout（日志 first tint 行看 via=image 还是 layer.contents、
  image 尺寸/capInsets；no bubble image yet 行表示当时没拿到图）。
  若图加载后无 layout 触发，可能要滚动一下才上色。
- PNG 替换气泡图（锤子助手 ChatRoom_Bubble_Text_…）染色后形状/尾巴
  是否与原图一致、capInsets 为零时拉伸是否变形，需真机看。
- 按下高亮态：HL 图若走 highlightedImage 单独通道，按下瞬间可能
  闪回原色；HL 图若直接换 image，本版会重新染色。未验证。
- 微信若在每次 layout 把 image 重置回原图，本版会每次设回染色图
  （缓存命中、开销小），是否引起反复 layout 未验证。
- 自绘调色页：色板/色相条拖动、Hex 与 RGBA 输入、透明度 A 效果、
  预览布局、滚动与键盘遮挡，未真机验证。
- RichTextView 是否吃 setTextColor（不吃则深色气泡上文字可能看不清）。
- 设置入口类名匹配（Setting/More/Profile）：没按钮看 BubbleMerge.log 的
  vc seen / settings button added 行定位真实类名。
- 与主题盒子/锤子助手/WeChatStyle 叠加冲突：本版染的是当前显示的
  气泡图本身，主题盒子/锤子换图后会按新图重新染色只换色；
  叠加效果未验证。
