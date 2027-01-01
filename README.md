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
