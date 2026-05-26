# Claude Desktop 沙箱启动失败 — 问题分析与解决方案

## 问题现象

Claude Desktop 启动后提示"沙箱无法启动"（sandbox unable to start）。

## 根本原因

Claude Desktop 的本地 Agent 模式（cowork/local-agent-mode）依赖一个 Linux VM 沙箱。该 VM 需要一个约 **10GB** 的根文件系统镜像 `rootfs.img`，首次启动时自动下载。

**在中国大陆网络环境下，`api.anthropic.com` 被墙，导致 `rootfs.img` 永远无法下载完成。**

### 技术细节

| 组件 | 说明 |
|------|------|
| 沙箱机制 | macOS Virtualization framework + gVisor 用户态网络栈 |
| VM 镜像 | `rootfs.img`（~10GB）+ `rootfs.img.zst`（压缩包 ~2GB） |
| 下载方式 | Electron 的 `net` 模块（SimpleURLLoaderWrapper）直连 `api.anthropic.com` |
| 存储路径 | `~/Library/Application Support/Claude(-3p)/vm_bundles/claudevm.bundle/` |
| 日志路径 | `~/Library/Logs/Claude(-3p)/cowork_vm_node.log` |

### 部署模式

Claude Desktop 有两种部署模式，数据目录不同：

| 模式 | deploymentMode | 数据目录 |
|------|---------------|---------|
| 国际版（1p） | 不存在该字段 | `~/Library/Application Support/Claude/` |
| 第三方版（3p） | `"3p"` | `~/Library/Application Support/Claude-3p/` |

由 `~/Library/Application Support/Claude(-3p)/claude_desktop_config.json` 中的 `deploymentMode` 字段决定。

## 日志分析

### 症状 A：rootfs.img 缺失

```
[Bundle:status] rootfs.img missing
[VM] Loading @ant/claude-swift module...
[VM] Module loaded successfully
rootfs.img not found, downloading...
Downloading rootfs.img...
```

下载启动后又回到 `rootfs.img missing`，说明下载失败，沙箱回退到等待状态。

### 症状 B：网络错误

```
[error] [VM:start] Startup failed: Error: Request error: net::ERR_CONNECTION_CLOSED
```

Electron 的 net 模块直连 `api.anthropic.com` 时连接被重置。这是 GFW 对 Anthropic API 域名的典型处理。

### 症状 C：下载成功但 VM 内 API 不通

```
[VM:start] Startup complete, total time: 2572003ms
[VM] API reachability: PROBABLY_UNREACHABLE
[VM] API reachability: UNREACHABLE
```

`rootfs.img` 已下载，VM 已启动，但 VM 内部无法访问 `api.anthropic.com`。这是因为 VM 使用独立的 gVisor 网络栈（内部 IP 172.16.10.x），不走宿主机代理。

**注意**：沙箱启动 ≠ VM 内 API 通。沙箱启动只需要 `rootfs.img` 存在且 VM 能 boot。VM 内 API 不通是更深层的问题，影响 Agent 功能但不影响沙箱本身启动。

## 为什么 HTTP 代理不够

Claude Desktop 是 Electron 应用，**不会**自动使用 macOS 系统代理设置（HTTP/HTTPS 代理）：

1. Electron 的 `net` 模块不读取 `scutil --proxy` 的系统代理
2. `claude_desktop_config.json` 中的 `env` 字段不会被 Electron 读取为环境变量
3. shell 环境变量（`HTTP_PROXY`）对 GUI 应用无效

**唯一可靠的方案是 TUN 模式**（Clash Verge / Mihomo Party 的 TUN 模式），它创建虚拟网卡，在内核层面拦截所有流量。

## 解决方案

### 前提条件

- Apple Silicon Mac（M1/M2/M3/M4）或支持 VT-x 的 Intel Mac
- Clash Verge Rev / Mihomo Party 开启 **TUN 模式**
- 确认 `api.anthropic.com` 可达：`curl -I https://api.anthropic.com` 应返回 HTTP 403（正常，因为未带 API Key）

### 一键修复

```bash
# 赋予执行权限
chmod +x claude-sandbox-fix.sh

# 查看当前状态
./claude-sandbox-fix.sh --status

# 执行修复（清理 VM 缓存 + 强制重新下载）
./claude-sandbox-fix.sh

# 如需彻底重置
./claude-sandbox-fix.sh --reset
```

### 手动修复步骤

1. **退出** Claude Desktop
2. **删除** VM bundle：
   ```bash
   rm -rf ~/Library/Application\ Support/Claude-3p/vm_bundles/claudevm.bundle
   # 或国际版：
   rm -rf ~/Library/Application\ Support/Claude/vm_bundles/claudevm.bundle
   ```
3. **确保 TUN 模式**已开启（Clash Verge → 设置 → TUN 模式）
4. **重新启动** Claude Desktop：`open -a Claude`
5. **等待** 20-40 分钟（下载 10GB 镜像）
6. **监控日志**：`tail -f ~/Library/Logs/Claude-3p/cowork_vm_node.log`

### 成功标志

日志中出现以下内容：

```
rootfs.img.zst checksum validated
All files ready in .../vm_bundles/claudevm.bundle
VM boot completed
Network status: CONNECTED
Startup complete
```

且 `rootfs.img` 文件存在于 bundle 目录（非临时目录）：

```bash
ls -lh ~/Library/Application\ Support/Claude-3p/vm_bundles/claudevm.bundle/rootfs.img
# 应显示约 10GB 的文件
```

## 常见问题

### Q: TUN 模式已开，但仍下载失败？

检查 `cowork_vm_node.log`：
```bash
tail -f ~/Library/Logs/Claude-3p/cowork_vm_node.log
```

若看到 `net::ERR_CONNECTION_CLOSED`，说明 TUN 未生效。确认 Clash 的 TUN 模式确实已启动（`ifconfig utun` 应有输出）。

### Q: 下载到一半 Claude 退出了？

重新启动 Claude Desktop，下载会从断点继续（`.wvm-tmp-*` 临时目录会保留）。若未续传，运行 `./claude-sandbox-fix.sh --reset` 强制重新下载。

### Q: VM 启动成功但提示 API UNREACHABLE？

VM 内部（172.16.10.x）通过 gVisor 网络栈访问外网，TUN 模式可能覆盖不到。这是已知限制。不影响沙箱启动本身。

### Q: 适用于其他 Mac 吗？

脚本自动检测 3p/1p 部署模式，可在任意 Mac 上运行。只需确保目标 Mac 已配置 TUN 模式代理。

## 文件清单

| 文件 | 说明 |
|------|------|
| `claude-sandbox-fix.sh` | 自动诊断与修复脚本 |
| `claude-sandbox-fix.md` | 本文档 |

## 关键路径速查

```
# 数据目录（3p版）
~/Library/Application Support/Claude-3p/

# VM 镜像
.../vm_bundles/claudevm.bundle/rootfs.img          # 10GB 根文件系统
.../vm_bundles/claudevm.bundle/rootfs.img.zst       # 2GB 压缩包
.../vm_bundles/claudevm.bundle/sessiondata.img       # 会话数据
.../vm_bundles/claudevm.bundle/vmIP                  # VM 内部 IP (172.16.10.3)
.../vm_bundles/claudevm.bundle/gvisorMacAddress      # gVisor MAC

# 日志
~/Library/Logs/Claude-3p/cowork_vm_node.log          # VM/沙箱日志
~/Library/Logs/Claude-3p/main.log                     # 主进程日志

# 配置
.../claude_desktop_config.json                        # 桌面配置（含 deploymentMode）
```
