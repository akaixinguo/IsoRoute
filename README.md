# fpm-ebpf-agent

FPM → eBPF 路由安装加速原型, 包含 `fpm-agent` 与 eBPF 的核心代码、构建入口和必要实验脚本。

## 范围

保留：

- `bpf/`：TC eBPF 路由器与 canary 程序，`vmlinux.h`
- `cmd/`、`internal/`、`pkg/`：agent 入口、FPM 解码/分发、eBPF map 管理、netns cookie 工具
- `tools/`：FPM 发送/接收、netlink 注入、eBPF trie 注入等 C 工具源码
- `scripts/measurements/`、`scripts/Network*/`、`route_bench/`：实验与拓扑构建脚本
- `configs/frr/`：FRR 配置样例



## 环境要求

- Linux 内核 ≥ 6.2（用到 `bpf_cast_to_kern_ctx`、`bpf_redirect_neigh`）
- Go ≥ 1.24，依赖见 `go.mod`
- clang / llvm / bpftool（编译 `bpf/` 需要）
- Docker（运行实验拓扑需要）

## 构建

```bash
make build                 # 生成 bin/fpm-agent
make test                  # Go 单测
cd bpf && make             # 生成 *.bpf.o
cd ../tools/<tool> && make # 编译单个 C 工具
```

## Docker 镜像

实验脚本默认使用以下本地镜像标签。公开环境请从 Docker Hub 拉取后按同名 tag 导入，或将脚本中的 `DOCKER_IMAGE` / `IMAGE` 改成你的命名空间：

- `frr-ospf-nflood-nage-nkrnl:v3.0` / `v2.0` / `sharpd`
- `frr-ospf-nflood-nage:sharpd`
- `frr-no-netlink-listen:sharpd` / `sharpd_v2`
- `quay.io/frrouting/frr:9.1.3` / `10.2.5`
- `frrouting/frr:latest`
- `pierky/bird:2.17.1`
- `alpine:latest`

例如：

```bash
docker pull <DOCKERHUB_USER>/frr-ospf-nflood-nage-nkrnl:v3.0
docker tag <DOCKERHUB_USER>/frr-ospf-nflood-nage-nkrnl:v3.0 frr-ospf-nflood-nage-nkrnl:v3.0
```

## 实验入口

- `scripts/Network/build_constellation_parallel.sh`：构建 FPM 实验拓扑
- `scripts/measurements/run_fpm_agent_scale_sweep.sh`：fpm-agent 规模扫描
- `scripts/measurements/run_fig7_multicore_scaling.sh`：多核扩展性
- `scripts/measurements/run_fig4_timing_breakdown.sh`：阶段耗时分解
- `scripts/measurements/stale_window/`：控制面/数据面 stale-window 测试

热路径约束见 `AGENT_MEMORY.md`：不同 router/cookie 之间不加共享锁，性能判断以 `bpftrace` 为准。
