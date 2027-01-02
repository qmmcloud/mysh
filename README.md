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

在原服务器的 root 终端执行下面的完整命令，无需卸载或重新输入面板参数。使用 `main` 上的新版安装脚本，`--version 1.0-rc3` 指定节点版本。请使用下方公开地址，旧发布标签中的脚本没有这次兼容性修复。

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- upgrade --version 1.0-rc3
```

安装脚本保留面板绑定、配置、凭据和服务设置。首次升级会短暂重启代理服务，现有连接可能断开。同版健康时重复执行不会重启。

如果两份程序已经是 rc3，但缺少本地安装脚本，或仍使用已知的旧版 rc3 脚本，重复执行上面的公开升级命令即可。预检只提示状态，升级只补齐或更新 `/etc/xboard-node/install.sh`。无法识别的本地脚本会保留并提示检查。

默认会备份并在升级失败时尝试恢复。**如需跳过备份和自动回退**，只执行下方这条命令。切换后若启动失败，服务可能保持停机，需要人工处理。

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- upgrade --version 1.0-rc3 --no-rollback
```

### 适用条件

- Linux x86_64（amd64），使用 systemd，已安装 curl 和可信根证书。
- 原版 v1.13 的节点程序与 `xbctl` 为脚本能识别的配套版本，配置与凭据完整。
- 服务正在运行且已启用开机自启，主服务文件可识别，systemd 已加载当前配置。
- 支持没有附加配置，或有一份、多份 systemd 附加配置（drop-in）。文件和所在目录须归 root 所有，组和其他用户不可写，不能是符号链接。
- 已有的内存限制、文件句柄限制、重启间隔等设置原样保留。无需新增、删除或修改这些设置。脚本不限制内存值，也不比较附加配置的文本、注释或排列顺序。
- 有附加配置时，脚本检查 systemd 合并后实际采用的启动命令。服务应由 root 在 `/etc/xboard-node` 下运行 `/usr/local/bin/xboard-node -c /etc/xboard-node/config.yml`，沿用原版的凭据文件设置。自定义启停命令、其他配置路径或更换服务用户等情况会在切换前停止，并提示冲突原因。

**升级前只读检查**

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s -- check --version 1.0-rc3
```

确认出现 `Installation: stock` 且检查成功。检查报错时保留原服务，先核对原因，不要为通过检查而删除现有配置。

**升级后验证**

```sh
sh /etc/xboard-node/install.sh status
xbctl health
```

确认在服版本为 `1.0-rc3`，健康检查返回 `ok`。
