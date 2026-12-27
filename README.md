# MAA 挂机监控

一个本地运行的《明日方舟》+ MAA 自动挂机监控小工具（Windows / PowerShell）。

- 监控 MAA 日志与游戏画面，发现 MAA 报错、卡住、长时间无动作、部署卡住时自动恢复
- MAA 识别错误、空闲待恢复或手动接管时，直接点击 MAA 的普通 Link Start；监控不再先退出到游戏主界面，也不使用依赖界面自动化的「单次运行」。普通 Link Start 仍按 MAA 自身已启用的任务执行（启用了“开始唤醒”时会包含它）。点击后以 gui.log 真实启动记录确认，失败不误报成功
- 面板、命令行和状态报告显示 MAA「开始唤醒」任务当前是否启用
- 支持通过 QQ 邮箱远程查询状态、截图、暂停/恢复、开启/关闭「开始唤醒」、接管、改肉鸽配置、关机/停止服务
- 邮件「关机」会等待并校验 Windows 的实际结果，成功才提示即将关机，失败会回复错误原因
- 满级停止自动待机；开通邮件指令可远程修改当前自动肉鸽配置
- 面板 + 常驻服务 + 托盘图标，附三个 exe 启动入口

- 暂停、恢复、停止服务与退出会协作取消并等待正在进行的恢复，核对进程身份后清理残留 worker；恢复日志明确记录启动失败，不再把“已点击”当成“已启动”

## 快速开始

1. 下载 Releases 里的 zip 并解压到固定目录
2. 双击 `MAA监控.exe`，按首次运行向导设置 MAA 和模拟器路径
3. 在面板「邮箱设置」中配置发件 QQ 邮箱和收件邮箱
4. 点「启动服务」

详细说明见：

- [MAA监控-使用说明.txt](MAA监控-使用说明.txt)
- [README-分发说明.txt](README-分发说明.txt)
- [MAA监控-版本变更记录.txt](MAA监控-版本变更记录.txt)

## 注意

- 不要上传自己的 `maa-monitor-config.json`、`mail-config.json`、`maa-monitor-state/`、日志和截图
- 本项目只是本地自动化辅助工具，与 MAA 官方无关；使用风险请自行评估
- 自动挂机/自动点击可能违反游戏用户协议，请自行决定是否使用

## 反馈与问题

- 请到 GitHub Issues 提交：https://github.com/chirirenko/MAA-Monitor-Arknight/issues
- 提交前请说明：Windows 版本、MAA 版本、问题现象、复现步骤（可在 `maa-monitor-state\logs` 找日志）。
- 注意：不要上传 `mail-config.json`、`maa-monitor-config.json` 或含个人邮箱/账号信息的截图。

## License

发布前请自行选择并添加 LICENSE（例如 MIT）。
