# sharpd dplane probe

这套脚本用于隔离 `sharpd -> zebra -> dataplane pthread -> provider` 路径，避免 OSPF 拓扑恢复带来的额外变量。

## 默认方案

- 清理当前 OSPF/SHARPD 实验环境
- 搭建一个 `1x1` 的 `sharpd` 容器场景
- 在 `S1_1` 上用 `sharpd` 注入 `50000` 条 `/32`
- 采样:
  - `show zebra dplane detailed`
  - `show zebra dplane providers`
- 然后移除这些路由，持续采样直到队列回落或超时

## 手动运行

```bash
sudo /home/liu/ebpf_code/fpm-ebpf-agent/scripts/measurements/sharpd_dplane_pipeline/run_sharpd_dplane_probe.sh
```

指定输出目录:

```bash
sudo /home/liu/ebpf_code/fpm-ebpf-agent/scripts/measurements/sharpd_dplane_pipeline/run_sharpd_dplane_probe.sh /tmp/sharpd_dplane_probe_manual
```

## 常用调参

```bash
sudo env \
  SHARP_ROUTE_COUNT=100000 \
  SAMPLE_INTERVAL_SEC=0.5 \
  POST_INSTALL_HOLD_SEC=10 \
  POST_REMOVE_TIMEOUT_SEC=600 \
  /home/liu/ebpf_code/fpm-ebpf-agent/scripts/measurements/sharpd_dplane_pipeline/run_sharpd_dplane_probe.sh
```

## 多轮重复测量

如果你想连续做多轮 `install/remove`，并把每轮的 install/remove 差异、回落时间和全程队列曲线一起保留下来，用这个入口：

```bash
sudo env \
  SHARP_TARGET_REGEX='^S[12]_[1-8]$' \
  SHARP_CYCLES=5 \
  SHARP_ROUTE_COUNT=50000 \
  SAMPLE_INTERVAL_SEC=0.5 \
  POST_INSTALL_HOLD_SEC=10 \
  POST_REMOVE_TIMEOUT_SEC=300 \
  /home/liu/ebpf_code/fpm-ebpf-agent/scripts/measurements/sharpd_dplane_pipeline/run_multi_cycle_sharpd_dplane_probe.sh \
  /tmp/sharpd_multicycle_2x8_r50k
```

如果你已经手工建好了环境，这个脚本不会建场/删场，只会在当前容器上循环执行。

## 主要输出

- `dplane_samples.csv`: 原始采样
- `dplane_summary.csv`: 每节点摘要
- `probe_phase.txt`: install/remove/quiet 时间点
- `sharp_install.log`: `sharp install routes ...` 原始输出
- `sharp_remove.log`: `sharp remove routes ...` 原始输出
- `queue_curve.svg`: 队列曲线

多轮脚本的主要输出:

- `dplane_samples.csv`: 全程原始采样，新增 `cycle_idx`
- `cycle_events.csv`: 每轮 install/remove/quiet 时间点
- `cycle_summary.csv`: 每轮 aggregate 峰值与 remove 后回落时间
- `node_cycle_summary.csv`: 每轮每节点摘要
- `sharp_install_rXX.log`: 第 `XX` 轮 install 输出
- `sharp_remove_rXX.log`: 第 `XX` 轮 remove 输出
- `queue_curve.svg`: 全程曲线
- `cycle_aggregate.svg`: 按轮峰值对比图

## 设计说明

- 默认用 `1x1`，因为这个实验的目的是确认 `sharpd` 压测下 dplane 队列语义，而不是测 OSPF 拓扑恢复。
- 如果需要多容器，只需调 `SHARP_PLANES` 和 `SHARP_SATS`，并修改 `SHARP_TARGET_REGEX` 选择采样目标。
