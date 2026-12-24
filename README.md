# xiaozhi-mobile

手机上跑的开源语音对话智能体客户端，Android、iOS 和鸿蒙都支持。服务端需要自己部署 [xiaozhi-esp32-server](https://github.com/xinnan-tech/xiaozhi-esp32-server)。

## 支持平台

| 平台 | 支持 | 下载地址 |
| --- | :---: | --- |
| Android | ✅ | [Releases 页下载](https://github.com/xinnan-tech/xiaozhi-mobile/releases) |
| 鸿蒙 | ✅ | 自行编译打包 |
| iOS | ✅ | 自行编译打包 |

## 能做什么

手动触发语音对话，支持实时打断。知识问答、文本朗读、语音输入。可以通过服务端接入工具调用。

![通话界面](./docs/slides/xiaozhi-home-call.svg)

![角色配置界面](./docs/slides/xiaozhi-role-config.svg)

## 快速开始

> [!WARNING]
> 服务端需为 **xiaozhi-esp32-server 0.9.9 或更高版本**。
> 本客户端使用自 0.9.9 起引入的 PCM 音频流，旧版服务端仅支持OPUS，无法与本客户端正常通信。

首次启动时需要填入自己的服务端地址，应用不预置任何默认服务端。

用之前需要先自己部署 xiaozhi-esp32-server 服务端。语音和文本会发送到客户端所连接的服务端，不要连来源不明的第三方服务端。

## 运行与打包

1. 安装 HBuilderX（最新正式版），导入本仓库目录。
2. 运行（真机调试）：
   - **Android**：「运行 → 运行到手机或模拟器」
   - **iOS**：「运行 → 运行到 iOS App 基座」，需自定义调试基座与 Apple 证书、描述文件
   - **鸿蒙**：「运行 → 运行到鸿蒙」，需 DevEco Studio 提供工具链与调试证书
3. 发行：
   - **Android**：每次发版自动云打包，见 Releases
   - **iOS**：「发行 → App-Android/iOS-云打包」，云打包无需 Xcode，需 Apple 证书与描述文件
   - **鸿蒙**：「发行 → App-Harmony-本地打包」，无云打包，需发布证书；不支持侧载

> 本项目含 UTS 原生插件，真机调试需自定义调试基座；调试基座不能上架，正式发行须重新打包。

## 已知限制

模型会出错，可能有事实性偏差，重要内容需要自己核实。

发音不准、说方言、周围吵的时候，识别准确率会明显下降。

没配内容安全策略的部署，不满足本项目要求的最低配置，不应直接面向公众提供服务。

## 合规与隐私

本项目提供客户端源代码和安装包，不自带模型，不运营在线服务，不托管任何用户数据。服务端地址由使用者在应用内自行填写，音频和文本会发送到该地址指向的服务端。

部署方需要履行的备案、算法备案、内容标识等义务见 [COMPLIANCE.md](./docs/COMPLIANCE.md)；音频采集、存储和数据流向见 [PRIVACY.md](./docs/PRIVACY.md)。
