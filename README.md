apk update

apk add curl

curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/refs/heads/main/ss2022.sh -o ss2022.sh

chmod +x ss2022.sh

./ss2022.sh


wget -N --no-check-certificate https://raw.githubusercontent.com/jinqians/ss-2022.sh/main/ss-2022.sh && chmod +x ss-2022.sh && ./ss-2022.sh

## 在 Alpine 上安装 Xboard-Node-QMM

在 Alpine 的 root 终端中，使用系统自带的 `wget` 和 `sh` 即可，无需安装 `curl`、`sudo` 或 Bash。QMM 和 LSJ 通用。

### 机器模式，直接复制运行

将下面整段粘贴到终端，按提示输入面板地址、机器编号和令牌。令牌输入时不会显示，粘贴后按回车即可。

```sh
(
  set -eo pipefail
  IFS= read -rp '面板地址（含 https://）：' panel
  IFS= read -rp '机器编号（machine-id）：' machine_id
  IFS= read -rsp '面板令牌（token）：' token
  printf '\n'
  wget -qO- https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh |
    XBOARD_INSTALL_TOKEN="$token" sh -s -- --mode machine --panel "$panel" --machine-id "$machine_id"
) </dev/tty
```

### 已有面板命令时，如何替换

**只替换 `--mode` 前的命令前缀，从 `--mode` 开始的所有面板参数原样保留。** 以下两条完整命令使用相同的示例地址、虚构令牌和机器编号，仅用于对照。

**面板原命令**

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sudo bash -s -- --mode machine --panel 'https://panel.example.com' --token 'DEMO_ONLY' --machine-id 72
```

**Alpine 完整命令**

```sh
wget -qO- https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- --mode machine --panel 'https://panel.example.com' --token 'DEMO_ONLY' --machine-id 72
```

单节点模式也只换前缀，保留面板给出的 `--mode node`、`--node-id` 和其余参数。详见 [Xboard-Node-QMM 安装与升级说明](xboard-node/README.md)。

## 从官方 Xboard-Node v1.13 直接升级到 QMM 1.0 rc3

在原服务器的 root 终端执行下面的完整命令，无需卸载或重新输入面板参数。使用 `main` 上的新版安装脚本，`--version 1.0-rc3` 指定节点版本。旧发布标签中的脚本不支持下方的内存配置。

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- upgrade --version 1.0-rc3
```

安装脚本保留面板绑定、配置、凭据和服务设置。首次升级会短暂重启代理服务，现有连接可能断开。同版健康时重复执行不会重启。

默认会备份并在升级失败时尝试恢复。**如需跳过备份和自动回退**，只执行下方这条命令。切换后若启动失败，服务可能保持停机，需要人工处理。

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- upgrade --version 1.0-rc3 --no-rollback
```

### 适用条件

- Linux x86_64（amd64），使用 systemd，已安装 curl 和可信根证书。
- 原版 v1.13 的节点程序与 `xbctl` 为脚本能识别的配套版本，配置与凭据完整。
- 服务正在运行且已启用开机自启，主服务文件可识别，systemd 已加载当前配置。
- 支持无额外配置，或仅有一个位于 `/etc/systemd/system/xboard-node.service.d/` 的普通 `.conf` 文件。目录和文件须归 root 所有，组和其他用户不可写，不得为符号链接。

额外配置仅支持以下三行，`340MiB` 也可以是 `600MiB`。按文件完整内容匹配（含末尾换行）。升级会保留已有设置，无需创建该文件。其他覆盖项、额外指令、修改启动命令均会阻止升级。

```ini
[Service]
Environment="GOMEMLIMIT=340MiB"
OOMScoreAdjust=-500
```

**升级前只读检查**

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- check --version 1.0-rc3
```

确认出现 `Installation: stock` 且检查成功。检查报错时保留原服务，先核对原因，不要删除内存保护设置。

**升级后验证**

```sh
sh /etc/xboard-node/install.sh status
xbctl health
```

确认在服版本为 `1.0-rc3`，健康检查返回 `ok`。
