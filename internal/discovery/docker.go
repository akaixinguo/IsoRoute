package discovery

import (
	"context"
	"fmt"
	"log/slog"
	"net"
	"strings"
	"time"

	"github.com/docker/docker/api/types"
	"github.com/docker/docker/api/types/container"
	"github.com/docker/docker/api/types/events"
	"github.com/docker/docker/api/types/filters"
	"github.com/docker/docker/client"

	"github.com/akaixinguo/fpm-ebpf-agent/pkg/netns"
)

const (
	// DefaultLabel is the Docker label used to identify FPM-enabled containers.
	DefaultLabel = "fpm=enabled"

	// reconnectDelay is the delay before reconnecting after an error.
	reconnectDelay = 5 * time.Second
)

// ContainerEventHandler is called when a container is started or stopped.
type ContainerEventHandler interface {
	// OnContainerStart is called when a container starts.
	OnContainerStart(info *ContainerInfo)

	// OnContainerStop is called when a container stops.
	OnContainerStop(info *ContainerInfo)
}

// DockerWatcher watches Docker container events and maintains container registry.
type DockerWatcher struct {
	client      *client.Client
	registry    *Registry
	networkName string
	label       string
	handler     ContainerEventHandler
	logger      *slog.Logger
}

// DockerWatcherConfig holds configuration for DockerWatcher.
type DockerWatcherConfig struct {
	// NetworkName is the Docker network to get container IPs from.
	// If empty, the first available network IP will be used.
	NetworkName string

	// Label is the Docker label filter (e.g., "fpm=enabled").
	// Only containers with this label will be tracked.
	Label string

	// Handler is called on container events (optional).
	Handler ContainerEventHandler

	// Logger is the logger to use (optional, defaults to slog.Default()).
	Logger *slog.Logger
}

// NewDockerWatcher creates a new Docker watcher.
func NewDockerWatcher(registry *Registry, config DockerWatcherConfig) (*DockerWatcher, error) {
	cli, err := client.NewClientWithOpts(
		client.FromEnv,
		client.WithAPIVersionNegotiation(),
	)
	if err != nil {
		return nil, fmt.Errorf("create docker client: %w", err)
	}

	// 验证 Docker 连接
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	_, err = cli.Ping(ctx)
	if err != nil {
		return nil, fmt.Errorf("ping docker: %w", err)
	}

	label := config.Label
	if label == "" {
		label = DefaultLabel
	}

	logger := config.Logger
	if logger == nil {
		logger = slog.Default()
	}

	return &DockerWatcher{
		client:      cli,
		registry:    registry,
		networkName: config.NetworkName,
		label:       label,
		handler:     config.Handler,
		logger:      logger,
	}, nil
}

// Run starts the watcher. It blocks until ctx is cancelled.
// It will automatically reconnect on errors.
func (w *DockerWatcher) Run(ctx context.Context) error {
	w.logger.Info("docker watcher starting",
		"network", w.networkName,
		"label", w.label,
	)

	// 初始同步
	if err := w.syncExisting(ctx); err != nil {
		w.logger.Error("initial sync failed", "error", err)
		// 继续运行，不要因为初始同步失败就退出
	}

	// 持续监听事件
	for {
		select {
		case <-ctx.Done():
			w.logger.Info("docker watcher stopping")
			return ctx.Err()
		default:
		}

		err := w.watchEvents(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			w.logger.Error("watch events error, reconnecting",
				"error", err,
				"delay", reconnectDelay,
			)
			time.Sleep(reconnectDelay)
			if err := w.syncExisting(ctx); err != nil && ctx.Err() == nil {
				w.logger.Error("resync after reconnect failed", "error", err)
			}
		}
	}
}

// syncExisting scans and registers all existing containers.
func (w *DockerWatcher) syncExisting(ctx context.Context) error {
	w.logger.Debug("syncing existing containers")

	// 构建过滤器
	args := filters.NewArgs()

	// 解析 label
	parts := strings.SplitN(w.label, "=", 2)
	if len(parts) == 2 {
		args.Add("label", w.label)
	} else {
		args.Add("label", parts[0])
	}
	args.Add("status", "running")

	containers, err := w.client.ContainerList(ctx, container.ListOptions{
		Filters: args,
	})
	if err != nil {
		return fmt.Errorf("list containers: %w", err)
	}

	for _, c := range containers {
		w.handleContainerStart(ctx, c.ID)
	}

	w.logger.Info("sync complete",
		"count", len(containers),
		"registered", w.registry.Count(),
	)

	return nil
}

// watchEvents listens for Docker container events.
func (w *DockerWatcher) watchEvents(ctx context.Context) error {
	args := filters.NewArgs()
	args.Add("type", "container")
	args.Add("event", "start")
	args.Add("event", "die")
	args.Add("event", "destroy")

	// 使用 types.EventsOptions 而不是 events.ListOptions
	msgCh, errCh := w.client.Events(ctx, types.EventsOptions{
		Filters: args,
	})

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()

		case err := <-errCh:
			return fmt.Errorf("docker events: %w", err)

		case ev := <-msgCh:
			w.handleEvent(ctx, ev)
		}
	}
}

// handleEvent processes a single Docker event.
func (w *DockerWatcher) handleEvent(ctx context.Context, ev events.Message) {
	// 检查 label
	if !w.hasRequiredLabel(ev) {
		return
	}

	containerID := ev.Actor.ID

	switch ev.Action {
	case "start":
		w.handleContainerStart(ctx, containerID)
	case "die", "destroy":
		w.handleContainerStop(containerID)
	}
}

// hasRequiredLabel checks if the event's container has the required label.
func (w *DockerWatcher) hasRequiredLabel(ev events.Message) bool {
	if ev.Actor.Attributes == nil {
		return false
	}

	parts := strings.SplitN(w.label, "=", 2)
	labelKey := parts[0]
	labelVal := ""
	if len(parts) == 2 {
		labelVal = parts[1]
	}

	val, ok := ev.Actor.Attributes[labelKey]
	if !ok {
		return false
	}

	if labelVal != "" && val != labelVal {
		return false
	}

	return true
}

// handleContainerStart processes a container start event.
func (w *DockerWatcher) handleContainerStart(ctx context.Context, containerID string) {
	w.logger.Debug("container start event", "container_id", containerID[:12])

	info, err := w.inspectContainer(ctx, containerID)
	if err != nil {
		w.logger.Error("inspect container failed",
			"container_id", containerID[:12],
			"error", err,
		)
		return
	}

	if err := w.registry.Upsert(info); err != nil {
		w.logger.Error("register container failed",
			"container_id", containerID[:12],
			"error", err,
		)
		return
	}

	w.logger.Info("container registered",
		"name", info.Name,
		"ip", info.IP,
		"pid", info.PID,
		"cookie", info.Cookie,
	)

	// 调用 handler
	if w.handler != nil {
		w.handler.OnContainerStart(info)
	}
}

// handleContainerStop processes a container stop event.
func (w *DockerWatcher) handleContainerStop(containerID string) {
	w.logger.Debug("container stop event", "container_id", containerID[:12])

	info, ok := w.registry.DeleteByContainerID(containerID)
	if !ok {
		// 容器可能没有 label，或者之前 inspect 失败
		w.logger.Debug("container not in registry", "container_id", containerID[:12])
		return
	}

	w.logger.Info("container removed",
		"name", info.Name,
		"ip", info.IP,
		"cookie", info.Cookie,
	)

	// 调用 handler
	if w.handler != nil {
		w.handler.OnContainerStop(info)
	}
}

// inspectContainer retrieves container info from Docker.
func (w *DockerWatcher) inspectContainer(ctx context.Context, containerID string) (*ContainerInfo, error) {
	insp, err := w.client.ContainerInspect(ctx, containerID)
	if err != nil {
		return nil, fmt.Errorf("inspect: %w", err)
	}

	// 检查是否运行中
	if !insp.State.Running {
		return nil, fmt.Errorf("container not running")
	}

	pid := insp.State.Pid
	if pid <= 0 {
		return nil, fmt.Errorf("invalid pid: %d", pid)
	}

	// 获取 IP
	ip, err := w.getContainerIP(insp)
	if err != nil {
		return nil, fmt.Errorf("get IP: %w", err)
	}

	// 获取 netns cookie
	cookie, err := netns.GetCookie(pid)
	if err != nil {
		return nil, fmt.Errorf("get netns cookie: %w", err)
	}

	// 容器名（去掉前导 /）
	name := strings.TrimPrefix(insp.Name, "/")

	return &ContainerInfo{
		ContainerID: containerID,
		Name:        name,
		IP:          ip,
		PID:         pid,
		Cookie:      cookie,
	}, nil
}

// getContainerIP extracts the container's IP address.
func (w *DockerWatcher) getContainerIP(insp types.ContainerJSON) (net.IP, error) {
	networks := insp.NetworkSettings.Networks

	if len(networks) == 0 {
		return nil, fmt.Errorf("no networks attached")
	}

	var ipStr string

	// 优先使用指定的网络
	if w.networkName != "" {
		if netConf, ok := networks[w.networkName]; ok && netConf.IPAddress != "" {
			ipStr = netConf.IPAddress
		} else {
			for name, netConf := range networks {
				if strings.HasPrefix(name, w.networkName) && netConf.IPAddress != "" {
					ipStr = netConf.IPAddress
					break
				}
			}
			if ipStr == "" {
				available := make([]string, 0, len(networks))
				for name := range networks {
					available = append(available, name)
				}
				return nil, fmt.Errorf("network %q not found (available: %s)", w.networkName, strings.Join(available, ","))
			}
		}
	} else {
		// 使用第一个网络
		for _, netConf := range networks {
			if netConf.IPAddress != "" {
				ipStr = netConf.IPAddress
				break
			}
		}
	}

	if ipStr == "" {
		return nil, fmt.Errorf("no IP address found")
	}

	ip := net.ParseIP(ipStr)
	if ip == nil {
		return nil, fmt.Errorf("invalid IP: %q", ipStr)
	}

	return ip, nil
}

// Close closes the Docker client.
func (w *DockerWatcher) Close() error {
	return w.client.Close()
}
