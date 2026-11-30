# Network_bird_inject

该目录参考 `scripts/Network_sharpd` 的“批量路由注入”思路，但将注入端替换为 BIRD（Bird2）。注入路径为：BIRD `protocol static` 生成大量路由 → `protocol kernel` 将路由写入各自的 Linux netns 内核路由表。

默认行为是自建一组仅管理网（mgmt-only）的容器环境，并在每个容器的 netns 中预先启动一个独立的 BIRD 实例（控制 socket `/run/bird_inject.ctl`）。后续“注入”统一通过 `birdc configure` 热重载配置完成。

## 目录结构

- `build_constellation_parallel_netonly.sh`：创建 mgmt-only 容器与 netns 基础配置（dummy0 默认路由）
- `bird_inject_routes.sh`：批量 install/remove 路由（由 BIRD 注入内核）
- `run_bird_inject_test.sh`：一键跑通 build → inject → status → remove
- `delNet.sh`：清理容器、管理网络、/var/run/netns 链接与生成的配置目录

## 快速开始

创建 3x3 容器（delay 参数保留兼容性，但在 mgmt-only 模式下不使用）：

```bash
sudo ./build_constellation_parallel_netonly.sh 3 3 0ms
```

向所有容器并行注入 10000 条 /32 blackhole 路由：

```bash
sudo ./bird_inject_routes.sh install --count 10000 --jobs 16 --name-regex '^birdinj-.*$'
```

如果希望“尽量同时”开始注入（所有容器在同一个时间点开始启动/重载 BIRD 并导出到内核），可以加一个同步起跑延迟（例如 200ms）：

```bash
sudo ./bird_inject_routes.sh install --count 10000 --jobs 256 --sync-start-ms 200 --name-regex '^birdinj-.*$'
```

回收上一步注入（热重载为空配置，内核路由会被撤销，BIRD 实例保持运行）：

```bash
sudo ./bird_inject_routes.sh remove --jobs 16 --name-regex '^birdinj-.*$'
```

清理环境：

```bash
sudo ./delNet.sh
```

一键跑通（默认 3x3、10000 routes/container）：

```bash
sudo ./run_bird_inject_test.sh
```

## 复用其它目录的容器

如果你已经用 `scripts/Network_bird` 建过容器（默认 label 为 `bird=enabled`，容器名形如 `bird-S1_1`），可以不运行本目录的 build 脚本，直接通过环境变量/参数复用：

```bash
sudo LABEL_KEY=bird LABEL_VAL=enabled ./bird_inject_routes.sh install --name-regex '^bird-.*$' --count 5000
```

注意：本目录的 `install` 只做热重载，如果目标容器内尚未启动注入用的 BIRD 实例（`/run/bird_inject.ctl` 不存在），会失败。此时需要自行在目标容器 netns 中用 `bird -c /tmp/bird_inject_<container>.conf -s /run/bird_inject.ctl -P /run/bird_inject.pid` 先启动一次，或直接使用本目录的 build 脚本创建环境。
