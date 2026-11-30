.PHONY: build run test lint clean deps

# 变量
BINARY_NAME=fpm-agent
BUILD_DIR=bin
CMD_DIR=cmd/agent

# Go 命令
GOCMD=go
GOBUILD=$(GOCMD) build
GOTEST=$(GOCMD) test
GOMOD=$(GOCMD) mod

# 默认目标
all: deps build

# 下载依赖
deps:
	$(GOMOD) download
	$(GOMOD) tidy

# 构建
build:
	@mkdir -p $(BUILD_DIR)
	$(GOBUILD) -o $(BUILD_DIR)/$(BINARY_NAME) ./$(CMD_DIR)
	@echo "Build complete: $(BUILD_DIR)/$(BINARY_NAME)"

# 运行（需要 root）
run: build
	sudo ./$(BUILD_DIR)/$(BINARY_NAME)

# 测试
test:
	$(GOTEST) -v ./...

# 测试覆盖率
test-coverage:
	$(GOTEST) -v -coverprofile=coverage.out ./...
	$(GOCMD) tool cover -html=coverage.out -o coverage.html
	@echo "Coverage report: coverage.html"

# 代码检查
lint:
	@{ \
	  tc=$$(sed -n 's/^toolchain //p' go.mod | head -n 1); \
	  cur=$$(command -v golangci-lint || true); \
	  if [ -z "$$cur" ]; then \
	    echo "Installing golangci-lint..."; \
	    if [ -n "$$tc" ]; then GOTOOLCHAIN="$$tc" go install github.com/golangci/golangci-lint/cmd/golangci-lint@latest; else go install github.com/golangci/golangci-lint/cmd/golangci-lint@latest; fi; \
	  else \
	    gv=$$(golangci-lint version 2>/dev/null | sed -n 's/.*built with \\(go[0-9.]*\\).*/\\1/p'); \
	    case "$$gv" in \
	      go1.24*|go1.25*|go1.26*|go1.27*) ;; \
	      *) echo "Reinstalling golangci-lint (built with $$gv)..."; if [ -n "$$tc" ]; then GOTOOLCHAIN="$$tc" go install github.com/golangci/golangci-lint/cmd/golangci-lint@latest; else go install github.com/golangci/golangci-lint/cmd/golangci-lint@latest; fi ;; \
	    esac; \
	  fi; \
	}
	golangci-lint run ./...

# 格式化
fmt:
	$(GOCMD) fmt ./...

# 清理
clean:
	rm -rf $(BUILD_DIR)
	rm -f coverage.out coverage.html

# 帮助
help:
	@echo "Available targets:"
	@echo "  deps          - Download dependencies"
	@echo "  build         - Build the binary"
	@echo "  run           - Build and run with sudo"
	@echo "  test          - Run tests"
	@echo "  test-coverage - Run tests with coverage"
	@echo "  lint          - Run linter"
	@echo "  fmt           - Format code"
	@echo "  clean         - Clean build artifacts"
