# 消息合并分组圆角气泡插件（探针版 v0.1）

目标：微信气泡改成 Muse App 形状——连发消息按单条/第一条/中间/最后一条，
靠头像侧圆角大小不同；发送/接收气泡颜色可自定义（默认发送黑、接收白）。
环境：微信 8.0.81，LCSign 注入 arm64 dylib，非越狱。

## 本版是什么
探针版：不改任何 UI，只打日志，验证微信 8.0.81 内部类名和聊天页视图结构。
候选类名来自旧版本公开资料，是否还存在【未验证】，日志会给出答案。
所有查找动态进行，找不到就跳过，不会崩微信；万一崩，LCSign LoadControl
有崩溃自愈自动禁用。

## 编译（GitHub Actions 云端 Mac）
1. 在 GitHub 建一个私有仓库，把本目录全部文件推上去（.github/workflows 一起）。
2. 推送后 Actions 自动跑 Build dylib；也可以在 Actions 页手动 Run workflow。
3. 跑完在该次运行的 Artifacts 里下载 BubbleMergeProbe，解压得到 .dylib。

注意：macOS runner 免费分钟消耗比 Linux 快，私有仓库额度有限【具体额度未验证】，
别频繁触发。

## 注入
1. 把 BubbleMergeProbe.dylib 传到手机，LCSign 里导入到微信的插件列表。
2. LoadControl 里确认它已开启，杀掉微信重开。
3. 进一个私聊、再进一个群聊，各停留几秒、上下滑一下。

## 导出日志
日志在微信沙盒 Documents/BubbleMergeProbe.log。
用 LCSign 的文件管理或文件 App 找到微信沙盒 Documents，导出该文件发回。
日志只记类名/视图层级，不记聊天内容。

## 下一步（拿到日志后）
- 确认聊天页 VC、cell、气泡视图的真实类名和层级。
- 第二版：私聊文本消息分组判断 + CAShapeLayer mask 圆角 + 气泡改色 + 设置入口。
- 第三版：群聊、语音、图片、分享卡片跟随。
