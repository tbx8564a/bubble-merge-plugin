# 气泡改色插件（v2.0）

目标：只改微信气泡颜色，不改形状、不做消息合并。
环境：微信 8.0.81，LCSign 注入 arm64 dylib，非越狱。
硬要求：轻量化，手机不能发热。单独插件，不要三指手势。

## v2.0 做什么
- 只处理文本气泡（TextMessageCellView）。图片/语音/分享卡片不动。
- 改色不改形：保留微信原生气泡图（YYAsyncImageView，含尾巴/圆角原样），
  把原图 alpha 当 mask、按 capInsets 用 contentsCenter 九宫格拉伸，
  上面盖纯色层只换颜色；原图隐藏防串色。无分组圆角、无 mask 形状改变、
  无行高/间距改动（v1.x 分组逻辑已全部删除，旧残留层会自动清掉）。
- 四色独立：白天发送/白天接收/夜晚发送/夜晚接收，
  默认白天发送黑、接收白，夜晚发送黑、接收深灰。
  文字色按底色亮度自动黑/白，时间小字半透明跟随。
- 设置入口：「我/设置」页顶部「气泡颜色」按钮行，
  点开自绘调色页：顶部取消/标题/确认，
  「我发送/对方发送」+「亮色模式/深色模式」两个分段四项一页切换，
  Hex 输入 + 当前色圆点、饱和度/明度色板 + 色相条（RGB 色盘）、
  R/G/B/A 滑杆带数值框（A 为透明度百分比）、预设色圆点、恢复默认，
  底部 3 条同形状气泡预览实时随调色变。
  四项草稿确认才一起保存、取消不保存，存 NSUserDefaults，保存后立即刷新。
- 轻量化：无轮询无定时器，只在 cell layout 时确保颜色层在位（值没变不重设）；
  诊断日志只写启动/hook/首次 apply 几行到 Documents/BubbleMerge.log。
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
- YYAsyncImageView 是否暴露 image 属性、异步加载完成时机：
  取不到图时本版不动气泡（日志 first apply 行可看 image 尺寸/capInsets）；
  若图加载后无 layout 触发，可能要滚动一下才上色。
- capInsets 是否为零：为零时 mask 整图拉伸，尾巴/圆角可能变形，需看真机。
- 按下高亮态（HL 图切换）颜色层是否跟随，未验证。
- 自绘调色页：色板/色相条拖动、Hex 与 RGBA 输入、透明度 A 效果、
  预览布局、滚动与键盘遮挡，未真机验证。
- RichTextView 是否吃 setTextColor（不吃则深色气泡上文字可能看不清）。
- 设置入口类名匹配（Setting/More/Profile）：没按钮看 BubbleMerge.log 的
  vc seen / settings button added 行定位真实类名。
- 与主题盒子/锤子助手/WeChatStyle 叠加冲突：主题盒子换了气泡图时
  本版 mask 跟随其图形状只换色，叠加效果未验证，建议先关其他气泡插件测。
