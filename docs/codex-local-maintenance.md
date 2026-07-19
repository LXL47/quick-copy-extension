# Quick Copy 本机维护说明

## Deploy 管理边界

Quick Copy 是纯浏览器扩展，没有本机后台进程、CLI、Secret或服务器依赖。项目登记为 `pull_and_apply` 的原因仅是：Workspace Manager需要在安全拉取后物化稳定扩展目录，并产生人工加载或重载动作。

Adapter `scripts/local-apply.ps1`只执行以下操作：

- 校验Manifest V3、Service Worker和图标引用；
- 复制明确的扩展运行文件到按提交分隔的不可变Release；
- 原子切换稳定扩展目录；
- 首次返回 `load_browser_extension`，扩展内容变化时返回 `reload_browser_extension`。

它不会启动进程、修改注册表、关闭浏览器或自动操作扩展管理页。源码完成不代表当前浏览器已经加载受管目录。

## 受管目录

```text
%LOCALAPPDATA%\DeployWebhook\workspace-manager\projects\quick-copy-extension\
  adapter-state.json
  extension\
  releases\<commit>\extension\
```

浏览器只加载稳定的 `extension` 目录。旧稳定目录改名为 `extension-rollback-*` 保留，自动更新不永久删除它。

## 人工动作

| 动作码 | 处置 |
|---|---|
| `load_browser_extension` | 打开 Chrome/Edge 扩展页，开启开发者模式并加载 `aiContext.extensionPath` |
| `reload_browser_extension` | 在扩展页重载 Quick Copy |

Workspace Manager应通过Device Task和Alert Hub通知用户，不得把动作已生成描述成浏览器已经完成加载。

## 验证

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\local-apply.ps1 -Check -Json
```

真实 `-Apply` 会写 `%LOCALAPPDATA%\DeployWebhook`，留到设备接管验收任务执行。
