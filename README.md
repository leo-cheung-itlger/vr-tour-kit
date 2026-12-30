# 悟空 VR 观佛 · 公测 1

**作者尚未亲自佩戴头显验证。** 仅在模拟目录测试过安装和卸载。Quest 3 和 PICO Space Pro 的双眼随动、帧率、血条隐藏、桌面镜像恢复和异常退出后的还原都待验证。

这是非官方单机工具，仅供 Windows x64、Steam 版《黑神话：悟空》和 SteamVR（OpenVR）使用。范围限第三章小雷音寺大雄宝殿的三个机位。请保持初始 HUD 可见，勿叠加其他模组、飞行控制或注入器。

**游戏可能自动保存。** 请使用独立 Windows 用户、独立干净游戏库和可回退的测试进度，先备份并隔离云同步。无法隔离时请勿安装。黑屏、单眼不动或不适时立即停止。

[下载安装包](https://github.com/leo-cheung-itlger/vr-tour-kit/releases/download/v0.1.0-alpha.2.rc2-public.1/WukongVRTour-0.1.0-alpha.2.rc2-public.1.zip) · [下载 SHA-256 校验文件](https://github.com/leo-cheung-itlger/vr-tour-kit/releases/download/v0.1.0-alpha.2.rc2-public.1/WukongVRTour-0.1.0-alpha.2.rc2-public.1.zip.sha256)

1. 在下载目录打开 PowerShell，运行 `Get-FileHash .\WukongVRTour-0.1.0-alpha.2.rc2-public.1.zip`，逐位对照校验文件，忽略大小写。不一致就停止。
2. 完整解压安装包，保留文件夹用于卸载。先读《使用说明》，退出游戏和注入器，依次双击「0 检查环境」「1 一键安装」。安装器会向游戏目录写入模组，从上游下载并校验 UEVR、B1CSharpLoader 和 Give Me Everything。离线方法见《下载依赖》。
3. 按说明进殿站稳后用「2 启动观佛」。结束时先点「返回并暂停」，确认恢复后退出游戏和面板，关闭注入器，再用「3 卸载还原」。请按包内《反馈模板》描述问题，只交脱敏文字。

[反馈模板](WukongVRTour/反馈模板.md) · [来源与许可](WukongVRTour/来源与许可.md) · [Valve 许可](WukongVRTour/LICENSE.openvr.txt)

## 源码说明

安装请使用上面的 ZIP。GitHub 自动生成的源码包缺少两个可执行文件。公测 1 沿用 RC2 的程序和内部版本号，只更新说明并增加反馈模板。

用 Visual Studio 2022 x64 开发者命令行在 native 下分别执行 `build_session.cmd session` 和 `build_session.cmd comfort`。两个生成文件对应 WukongVRTour/app 下的 session.exe 和 comfort.exe。编译器版本可能影响摘要，安装器按 app/catalog.json 中的发行摘要校验。其余脚本和默认参数与安装包一致。
