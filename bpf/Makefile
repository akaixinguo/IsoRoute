# eBPF 编译 Makefile

CLANG ?= clang
LLC ?= llc
BPFTOOL ?= bpftool

# 内核头文件路径
KERNEL_HEADERS ?= /usr/include

# 编译选项
EXTRA_CLANG_FLAGS ?=
CLANG_FLAGS := -O2 -g -target bpf \
    -D__TARGET_ARCH_x86 \
    -I$(KERNEL_HEADERS) \
    -Wall -Werror \
    $(EXTRA_CLANG_FLAGS)

# 目标文件
BPF_OBJS := router.bpf.o canary_switch.bpf.o canary_trace.bpf.o

.PHONY: all clean force_vmlinux

all: $(BPF_OBJS)

# 【修改点 1】: 在依赖中显式加入 vmlinux.h
# 这样 Make 就会在运行 clang 之前先确保 vmlinux.h 存在
router.bpf.o: router.bpf.c vmlinux.h
	$(CLANG) $(CLANG_FLAGS) -c $< -o $@

canary_switch.bpf.o: canary_switch.bpf.c vmlinux.h
	$(CLANG) $(CLANG_FLAGS) -c $< -o $@

canary_trace.bpf.o: canary_trace.bpf.c vmlinux.h
	$(CLANG) $(CLANG_FLAGS) -c $< -o $@

# 【修改点 2】: 生成 vmlinux.h
# 如果你希望它不仅仅是在“缺失”时生成，而是“每次都重新生成”（即使文件存在），
# 可以加一个 .PHONY 的依赖 (force_vmlinux)
vmlinux.h: force_vmlinux
	$(BPFTOOL) btf dump file /sys/kernel/btf/vmlinux format c > $@

# 这是一个空目标，用于强制依赖它的目标每次都更新
force_vmlinux:

clean:
	rm -f *.o vmlinux.h
