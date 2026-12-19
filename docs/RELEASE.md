# 发版手册

这份文档是发版的操作手册。**用户说"发个版本"时，按这里的步骤做，不要再去猜流程。**

## 一、一次发版要动哪些地方

只有两处，其余全自动：

| 位置 | 改什么 | 约束 |
|---|---|---|
| `manifest.json` 的 `versionName` | 用户能看到的版本号，如 `0.1.0` | 纯数字三段式，不带 `v` |
| `manifest.json` 的 `versionCode` | Android 内部版本号，整数 | 必须比上一次大，规则见下 |

然后打一个 **`v` + versionName** 的 tag 推上去，比如 versionName 是 `0.1.0` 就打 `v0.1.0`。

推送 tag 后 `.github/workflows/build-android.yml` 自动触发：装 HBuilderX → 登录 DCloud → 校验签名 → 云打包 → 下载 apk → 上传 artifact → 挂到 Release。**不需要手动点任何按钮。**

## 二、版本号怎么编排

版本号由我自己根据改动幅度决定，不用问用户。判断依据是**上一次发版之后 main 分支的全部变更**。

先找出上一次发版：

```bash
git tag -l 'v*' --sort=-v:refname | head -1    # 上一个发版 tag，没有就是首次发版
git log <上一个tag>..main --oneline            # 这期间改了什么
```

按下面的规则挑版本号：

| 改动性质 | 怎么加 | 例子 |
|---|---|---|
| 只有修 bug、改文案、改样式、CI/文档改动 | **第三位 +1**（patch） | `0.1.0` → `0.1.1` |
| 有用户能看见的新功能、新页面、新选项 | **第二位 +1，第三位归零**（minor） | `0.1.0` → `0.2.0` |
| 不兼容的改动（删掉功能、改了数据格式、换签名） | **第一位 +1，后两位归零**（major） | `0.1.0` → `1.0.0` |

**versionCode = major × 10000 + minor × 100 + patch**，跟 versionName 对得上且天然递增。当前 `0.1.0` 对应 `100`，`0.1.1` 就是 `101`，`0.2.0` 就是 `200`。

项目还在 0.x 阶段，major 平时用不上；只有真出现不兼容改动才动第一位。

首次发版时仓库还没有任何 tag，就以 `manifest.json` 现有的 versionName 为准，versionCode 保持不变。

## 三、发版步骤

```bash
# 1. 确认 main 是最新的
git pull origin main

# 2. 按上面的规则定出版本号，改 manifest.json 的 versionName 和 versionCode

# 3. 提交并推送
git add manifest.json
git commit -m "版本号升到 X.Y.Z"
git push origin main

# 4. 打 tag 并推送（这一步触发自动打包）
git tag vX.Y.Z
git push origin vX.Y.Z
```

推完 tag 就去看 Actions 页面（仓库的 Actions 标签 → Build Android），等这次 run 跑完。

## 四、发完怎么确认

> 这条链路已经完整跑通过一次：2026-12-19 发布 `v0.1.0`，run 50426292255 全部步骤绿，Release 上的附件是裸 apk（26046782 字节，签名完整）。照着做就行。

Actions 页面上这次 run 的步骤应该依次是绿的：

```
检出代码 → 检查 Secrets → 读取版本号 → 校验 tag 与版本号一致
→ 安装 HBuilderX → 登录 DCloud → 准备 keystore → 云打包
→ 取回 apk → 上传 artifact → 发布到 Releases
```

然后去仓库的 Releases 页面，确认有 `vX.Y.Z` 这个 Release，且附件里有 `xiaozhi-android-vX.Y.Z.apk`。

**没出包时的排查顺序**：

1. 看「云打包」步骤的日志末尾。出现 `You have packed many times today` 就是 **DCloud 今天的打包次数用完了**，隔天再跑，不是代码问题。
2. 看「取回 apk」步骤。工作流会直接提示是不是配额问题。
3. 看「校验 tag 与版本号一致」这步。tag 名和 versionName 对不上就会在这里停。
4. 云打包步骤里出现过「请安装compile-dart-sass插件后重试」是正常的——HBuilderX 会自己从插件市场装上再重跑一次，成功就行。

## 五、两条发版路径

- **`git push origin vX.Y.Z`**（推荐）：tag 推上去后 workflow 自己建 Release 并挂 apk。
- **GitHub 页面点 "Create a new release"**：勾 "Create new tag on publish" 会创建 tag 并触发同样的打包流程；workflow 发现 Release 已存在时只传附件、不重复创建。

两条路都通，别混着来——同一个 tag 别既从页面建 Release 又指望 workflow 建。

## 六、打包用到的密钥

仓库 Settings → Secrets and variables → Actions 里这六项，缺一个 workflow 会在「检查 Secrets」那步直接停下：

| Secret | 用途 |
|---|---|
| `DCLOUD_USERNAME` / `DCLOUD_PASSWORD` | DCloud 账号，云打包要登录 |
| `ANDROID_KEYSTORE_BASE64` | 签名证书文件的 base64 |
| `ANDROID_KEY_ALIAS` | 证书别名 |
| `ANDROID_KEY_PASSWORD` | 证书密码 |
| `ANDROID_STORE_PASSWORD` | 证书库密码 |

签名用的 keystore 是固定那一份，靠上面这些 secret 传进 CI。**换证书要连着改 secret**，不然新旧包签名对不上，用户装不上。

打包参数（包名、证书别名等）在 workflow 的 `env` 和「云打包」步骤里。
