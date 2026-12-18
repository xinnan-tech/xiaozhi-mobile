# OTA 地址校验与批量填充 设计

日期：2026-12-18

## 意图

首次安装的 4 个示例角色 OTA 地址全是空的，用户得挨个填一遍。补充地址时顺带把其他仍为空的角色一起配好，并且保证写进去的地址是真的能用的——省掉重复输入，也省掉「填完才发现地址是错的、拨号连不上」这一轮返工。

## 目标

- 保存角色时，除了格式校验，还要真实请求一次 OTA 接口，确认服务端确实有信息返回。
- 校验不通过：这个角色不保存，也不往任何其他角色写地址。
- 校验通过：把其他仍为空地址的角色一并填成同一个地址。
- 填完用 toast 告知用户，不额外弹窗打断。

## 不做

- 不覆盖已经配过地址的角色，哪怕它配的是另一个地址。
- 不改拨号流程：通话页仍按各角色自己的地址发起 OTA 请求。
- 不做「测试连接」按钮、地址历史、地址别名、多地址切换。

## 现状

- `pages/index/index.uvue`
  - `buildDefaultTeachers()`（173 行）：4 个示例角色，`address` 全是空串。
  - `clickCallBtn()`（677 行）：目标角色地址为空 → 弹「还没设置 OTA 地址」→ 确认后 `editTeacher()` 打开编辑抽屉。这是补地址的入口。
  - `saveRole()`（607 行）：唯一的保存入口，目前只有格式校验 `/^https?:\/\/\S+\/$/`，完全不联网。
- `services/xiaozhi.uts`
  - `XiaozhiClient.requestOta()`（195 行）：POST OTA 地址，带 `Device-Id` / `Client-Id` 头和设备信息体，成功时解析响应里的 `websocket.url`。private，没法给页面层复用。

## 方案

### 1. 抽出公共 OTA 客户端：`services/ota.uts`

把 `xiaozhi.uts` 里的 `buildDeviceInfo()`、`requestOta()`、`encodeParam()` 和 `CLIENT_ID` 搬到新文件，导出两个接口：

- `requestOta(url, deviceId) : Promise<string>` —— 返回拼好 token / device-id / client-id 的完整 WebSocket 地址。
- `checkOtaAddress(url, deviceId) : Promise<boolean>` —— 只回答「有没有信息返回」。

`XiaozhiClient.connect()` 改为调用 `requestOta()`，外部行为不变（现有通话链路已验证可用，这次只做搬家）。

**校验通过的标准**：HTTP 2xx，且响应 JSON 里有非空 `websocket.url`。跟实际拨号用同一套解析逻辑——只有响应体但没有 websocket 字段，算不通过。

校验请求用被编辑角色的 MAC 当 `Device-Id`，超时 10 秒。

### 2. 保存流程：`pages/index/index.uvue` 的 `saveRole()`

改成 async：

1. 清空字段错误，校验角色名称（沿用现有重名规则）。
2. 校验地址格式（沿用现有正则）；为空仍是「请填写 OTA 地址」。
3. 地址非空 → `await checkOtaAddress(url, mac)`：
   - 失败 → 把具体原因写进 `addressError`，**直接 return**：不保存当前角色，不动其他角色。
   - 同一个地址在本次会话里已经校验通过 → 跳过网络请求（页面内维护一个已验证地址集合），避免改个名字也白等一次。
4. 保存当前角色。
5. 收集其他 `address` 为空白的角色，批量填成同一个地址，`persist()`。
6. 有批量填充 → toast「已同时为 Leo、Mia、Bobo 填入该地址」。

校验期间保存按钮显示「校验中…」并禁用，防重复提交。

### 3. 拨号引导路径不变

`clickCallBtn` 检测到空地址 → 弹窗 → `editTeacher()` → 用户在抽屉里补地址 → 保存走上面同一条流程。拨号引导和角色编辑共用一套校验，没有第二份逻辑。

## 失败文案

- 网络不通 / 超时：`无法连接到该地址，请检查地址和网络`
- 返回非 2xx：`服务端返回 HTTP <code>`
- 响应里没有 websocket 字段：`该地址不是有效的 OTA 接口`

## 验证方式

- 本地起一个 OTA 服务，填真实地址，确认校验通过、其余三个角色被自动填上、toast 正确。
- 填一个不存在的地址，确认保存被拦下、其他角色仍然为空。
- 改回正确地址后正常拨号，确认通话链路没被这次重构影响。
