apk update

apk add curl

curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/refs/heads/main/ss2022.sh -o ss2022.sh

chmod +x ss2022.sh

./ss2022.sh


wget -N --no-check-certificate https://raw.githubusercontent.com/jinqians/ss-2022.sh/main/ss-2022.sh && chmod +x ss-2022.sh && ./ss-2022.sh

## 在 Alpine 上安装 Xboard-Node-QMM

在 Alpine 的 root 终端中，使用系统自带的 `wget` 和 `sh` 即可，无需安装 `curl`、`sudo` 或 Bash。QMM 和 LSJ 通用。

复制面板生成的完整安装命令，**只替换 `--mode` 之前的命令前缀，从 `--mode` 开始的所有参数原样保留**，包括面板地址、令牌和机器或节点编号。

**原命令前缀**

```sh
curl -fsSL https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sudo bash -s --
```

**替换为**

```sh
wget -qO- https://raw.githubusercontent.com/qmmcloud/mysh/main/xboard-node/install.sh | sh -s --
```

在新前缀末尾的 `--` 和原来的 `--mode` 之间保留一个空格，然后执行整条命令。详见 [Xboard-Node-QMM 安装与升级说明](xboard-node/README.md)。
