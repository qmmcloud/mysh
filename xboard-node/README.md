# Xboard-Node-QMM 1.0 rc3

Linux amd64 预发布版。支持运行中的 systemd 和 Alpine OpenRC。请在 root 终端执行。普通用户先用 `su -` 切换，或使用已有的授权提权方式。root 不需要 sudo 或 Bash。

## 一条命令安装或原地升级

复制面板命令中 **`--mode` 起的完整参数**，保留各自的面板地址、模式、令牌和编号。仅替换前面的下载及执行部分。旧命令里的 `sudo bash` 在下载脚本执行前就会运行，脚本无法替你改写已粘贴的命令。

**Debian 12 / 13，有 curl**

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- --mode machine --panel "$PANEL" --token "$TOKEN" --machine-id "$MACHINE_ID"
```

**Alpine 3.24，使用自带的 wget**

```sh
wget -qO- https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- --mode machine --panel "$PANEL" --token "$TOKEN" --machine-id "$MACHINE_ID"
```

示例中的变量须事先赋值。单节点注册使用 `--mode node` 和 `--node-id`。避免在命令历史和进程参数中留下真实令牌，可去掉 `--token "$TOKEN"` 并事先导出 `XBOARD_INSTALL_TOKEN_FILE`，指向 root 所有、权限 0600、只含单行令牌的文件。

两个工具都没有或缺少可信根证书时，先用本机软件源补齐下载前提。Debian 执行 `apt-get update && apt-get install -y --no-install-recommends curl ca-certificates`。Alpine 执行 `apk add --no-cache curl ca-certificates`。请保持 TLS 校验开启。安装脚本需要常规基础工具、flock 和服务管理命令。OpenRC 还需 supervise-daemon。仅有容器根文件系统并不足以启动服务。

## 检查与升级

官方 v1.13 可用新版公开脚本原地升级，原样保留已有的 systemd 附加配置。脚本按实际启动方式检查兼容性，不需要调整内存参数。请参阅[完整命令、适用条件及只读预检](../README.md#从官方-xboard-node-v113-直接升级到-qmm-10-rc3)。仅在明确不需要备份和自动恢复时，给 `upgrade` 加 `--no-rollback`。

- 直接下载脚本至受保护目录，用 `sh install.sh check` 只读预检。自动化场景请用 `下载命令 && sh install.sh ...` 明确捕获下载错误。管道退出码可能只反映最后一个命令。
- 运行 `xbctl health` 和 `sh /etc/xboard-node/install.sh status` 确认在服版本。已有 rc1 / rc2 可以重跑上面的完整命令，或使用 `xbctl upgrade`。部分旧版需要 curl。如果本地安装器在下载前退出，请从公开入口重新执行升级。
- 原版正常卸载后，可用公开脚本按原目标重装。已有配置和凭据会保留，残留的安装脚本会随安装更新。
- 同版且目标相同时，保留已有配置和凭据，服务健康时不重启。升级保留开机自启设置。已停止的服务不会被升级或启动。
- rc3 在内存中把负的 WebSocket 握手超时恢复到 15 秒。旧的 -1 / 3600 / 3600 / 3600 组合改用默认重试间隔，最长基础间隔 60 秒，另有随机延迟。面板允许时会恢复推送。断开时保留轮询和流量上报。升级不会重写上述配置文件。

## 查询状态与卸载

本地管理入口可用时可执行 `xbctl uninstall`。要使用最新版脚本，请从上方公开地址下载 `install.sh`，在下载目录中执行相应命令。

- `sh install.sh status` 可查询原版 v1.13 和 QMM rc1 / rc2 / rc3。请区分已安装版本和实际运行版本。程序缺失或版本无法识别时，脚本会提示异常。
- `sh install.sh uninstall` 可直接卸载已识别的 QMM rc1 / rc2 / rc3，默认保留配置和流量数据。`--purge` 会删除全部本地数据。原版请使用原版卸载命令。

缺少 `/usr/bin/xbctl` 快捷链接或 `/etc/xboard-node/install.sh` 时，仍可通过公开脚本升级或卸载。跨版本升级会重新写入这两个入口。同版健康时只提示缺失，保留现状。若快捷链接位置被其他文件占用，先核实归属。

[下载 rc3 程序、完整源码、许可和 SHA256SUMS](https://github.com/qmmcloud/mysh/releases/tag/xboard-node-v1.0-rc3)。对应源码为附件 `xboard-node-source.tar.gz`。
