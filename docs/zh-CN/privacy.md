# 隐私说明

[English](../en/privacy.md) | 简体中文 | [首页](../../README.zh-CN.md)

Altranscribe 没有账号，也没有自己的服务器，不收集使用数据。它只在下载模型和运行程序时，以及在你选用云端服务或主机时联网。

## 音频

Windows 和 Android 版处理实时音频时只放在内存里，不写成录音文件。

Mac、iPhone 和 iPad 版默认保存每次实时会话的录音，可以在开始前关闭「保存录音」：

- Mac 存在 `~/Documents/Altranscribe/Recordings/`，位置可以在设置里改。
- iPhone 和 iPad 存在「文件」App 的「我的 iPhone」或「我的 iPad」下，`Altranscribe/Recordings` 里。

iPhone 和 iPad 上，断网时的音频会先存在本机，用来补上缺的文字。

## 文稿和设置

| 平台 | 位置 |
| --- | --- |
| Windows | `%LOCALAPPDATA%\Altranscribe\` |
| Android | 应用的私有目录 |
| Mac | `~/Library/Application Support/Altranscribe/` |
| iPhone、iPad | 应用的私有目录 |

文稿留在发起任务的设备上，不会在设备之间同步。删除文稿不会删除你导入的音视频原文件。

## 会发送出去的内容

- 识别和文字处理都用本地模型时，不上传音频和文字。
- 使用云端服务时，音频和处理所需的文字会发送给所选的提供商。这些内容如何保存和使用、如何计费，以该提供商的条款为准。
- 用 Gemini 转录文件时，音频会临时上传到 Google，任务结束后应用会删除它。如果没能确认删除成功，应用会提示，这些临时文件会在 48 小时后过期。
- Android 手机或另一台 Windows 电脑使用主机的模型时，内容会发给那台主机。主机不保存客户端的文稿和录音。

## API Key 和密码

API Key 和主机凭据由操作系统加密保存：Windows 用 DPAPI，Android 用 Keystore，Mac、iPhone 和 iPad 用钥匙串。它们不会写进文稿，换设备后要重新填写。

## 网络连接

云端服务一律使用 HTTPS。

Windows 主机的局域网共享使用没有加密的 HTTP，只应在你信任的网络里打开。共享默认是关闭的。

自己搭建的文字服务可以用 HTTP 连接，范围只限本机。Mac、iPhone 和 iPad 版还可以连接局域网和 Tailscale 里的服务器，公网地址必须用 HTTPS。

## 日志

Windows 和 Android 版会写诊断日志，里面没有文稿和 API Key。在「设置 → 日志」可以打开，Android 上是「分享最新日志」。日志只留在本机，除非你自己发给别人。
