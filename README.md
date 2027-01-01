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

在原节点服务器的 root 终端执行下面的完整命令。无需先卸载，也无需重新输入面板地址、令牌、机器编号或节点编号。

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/xboard-node-v1.0-rc3/xboard-node/install.sh | sh -s -- upgrade
```

命令固定安装 QMM 1.0 rc3。安装脚本保留现有面板绑定、配置和凭据，备份原程序后替换节点程序及管理工具。首次切换会短暂重启代理服务，现有连接可能断开。同一版本健康时重复执行不会重启。

### 适用条件

- Linux x86_64（amd64），使用 systemd，已安装 curl 和可信根证书。已在 Debian 12 验证。
- 通过官方脚本标准安装的 v1.13，节点程序和 `xbctl` 必须是安装脚本可识别的配套版本，配置与凭据完整。
- `xboard-node` 服务正在运行且已启用开机自启，服务定义可识别，没有额外的 systemd 覆盖配置。

**升级前只读检查**（可选）

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/xboard-node-v1.0-rc3/xboard-node/install.sh | sh -s -- check
```

看到 `Installation: stock` 且检查成功，表示脚本识别了原版安装。如检查报错，请先核对原因，保留原服务。其他版本、自行修改的程序和非标准安装不能保证直接升级。

**升级后验证**

```sh
sh /etc/xboard-node/install.sh status
xbctl health
```

确认在服版本为 `1.0-rc3`，健康检查返回 `ok`。
