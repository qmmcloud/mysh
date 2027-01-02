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
- 运行 `xbctl health` 和 `sh /etc/xboard-node/install.sh status` 确认在服版本。已有 rc1 / rc2 可以重跑上面的完整命令，或使用 `xbctl upgrade`。旧版本本地升级入口需要 curl，缺少时请从上面的公网入口重跑。
- rc3 的本地安装脚本缺失或仍为已知旧版时，从上面的公开地址运行 `upgrade --version 1.0-rc3`。健康检查通过后只更新安装脚本，遇到未知脚本会停止。
- 仅接管安装脚本能识别的配套程序。已有相同目标会保留配置和凭据。同版健康时不重启。使用 `xbctl uninstall` 卸载，默认保留配置和流量数据。
- rc3 在内存中把负的 WebSocket 握手超时恢复到 15 秒。旧的 -1 / 3600 / 3600 / 3600 组合改用默认重试间隔，最长基础间隔 60 秒，另有随机延迟。面板允许时会恢复推送。断开时保留轮询和流量上报。升级不会重写上述配置文件。

[下载 rc3 程序、完整源码、许可和 SHA256SUMS](https://github.com/qmmcloud/mysh/releases/tag/xboard-node-v1.0-rc3)。对应源码为附件 `xboard-node-source.tar.gz`。
