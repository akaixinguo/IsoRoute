# Network_bird

该目录用于用 BIRD 路由套件（Bird2）替代 FRR，在每个容器内启动路由进程，并按 `Network` 目录相同的拓扑逻辑构建星座网络（veth + netem delay + dummy0 默认路由）。

## 目录结构

- `build_constellation_parallel.sh`：生成配置、创建/启动容器、配置 netns、建链、启动 BIRD
- `ipConfigFile_gen.py`：为每个容器生成 `veth_ip.conf`
- `birdConfigFile_gen.py`：为每个容器生成 `/etc/bird/bird.conf`
- `example_file/bird.conf.example`：BIRD 配置模板（OSPFv2，接口占位符）
- `start_bird.sh`：仅并行启动已存在容器内的 BIRD
- `stop_bird.sh`：仅并行停止已存在容器内的 BIRD
- `delNet.sh`：按 label 清理容器、配置目录与管理网络

## 使用方式

以 3x3 星座、链路时延 10ms 为例：

```bash
sudo ./build_constellation_parallel.sh 3 3 10ms
```

自定义镜像与管理网络前缀：

```bash
sudo DOCKER_IMAGE=pierky/bird:2.17.1 MGMT_NET_PREFIX=bird-mgmt ./build_constellation_parallel.sh 3 3 10ms
```

清理：

```bash
sudo ./delNet.sh
```

停止所有容器内的 BIRD：

```bash
sudo ./stop_bird.sh
```

进入某个容器查看 OSPF / 路由（不同镜像命令可能不同）：

```bash
docker exec -it bird-S1_1 sh
birdc show status
birdc show route
```
