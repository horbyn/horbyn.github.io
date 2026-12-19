---
title: eBPF 教程：精确地隔离已经建立的 TCP 连接（译文）
date: 2026-12-03 21:14:15
excerpt: 用 eBPF 迭代器与 kfunc 精确隔离已建立的 TCP 连接，无需杀进程或影响其他流量
tags: translation
---

> 原文地址：[eBPF Tutorial: Precisely Isolating Established TCP Connections](https://medium.com/@yunwei356/ebpf-tutorial-precisely-isolating-established-tcp-connections-9d08644b44b4)

一个出站 IP 地址刚被添加到威胁情报（threat-intelligence）黑名单，你的防火墙现在可以拒绝到这个地址的新连接了。但当你现在检查 `netstat`，你发现一个服务已经与这个目标地址保持了一个存活 TCP session。你需要立即关闭这个连接，但不能杀死进程，不能影响到不相关的流量，也不能白白让这个连接到达超时

这个咋一看很简单的要求，在传统工具这里却非常难做到：

- **杀死进程**肯定会影响到所有它建立的连接，而不仅仅是那个有问题的。更坏的是，进程是有可能在下次重启之后继续向相同的有问题地址发起重连的
- **防火墙规则**只能拦截新连接，但对之前已经建立的连接没有任何影响。即使通过 `iptables -m state --state ESTABLISHED` 匹配到已经存活的连接，但也只是过滤它后续的数据包，而不能把整个存活的连接断开
- **用户态工具**（比如 `tcpkill`）确实可以观测数据包，然后注入一个 TCP RST 返回响应。但这个方法会引起资源竞争：在这个工具观测到连接的时候，到真正发送 RST 之间，socket 状态是有可能改变的。而且 RST 注入需要猜测正确的序列号，这会导致在加密隧道或者某些网络环境中可能会失败

我们需要的是一个内核层面的机制，用来自动地识别和销毁一个特定的 socket 对象，并且没有任何资源竞争等副作用。这就是 Linux 6.5 引入的内核函数（kfunc）`bpf_sock_destroy`

本教程通过 BPF 迭代器（iterator）实现一个命令行工具，用来遍历内核的 TCP socket 表，根据特定的 IPv4 地址和端口，找到已经建立的连接，然后按需销毁它们。你将学到 BPF 迭代器是怎么在安全的前提下，带锁遍历内核数据结构，以及像 `bpf_sock_destroy` 这样的 Kfuncs（*译者注：Kfuncs 是一个专用名词，和内核函数不是同样的概念，因此不译，并且后文这个词总是首字母大写*）是怎样将内核操作暴露给 BPF 程序的

> 完整的代码：[https://github.com/eunomia-bpf/bpf-developer-tutorial/tree/main/src/51-tcp-quarantine](https://github.com/eunomia-bpf/bpf-developer-tutorial/tree/main/src/51-tcp-quarantine)

# 背景：BPF 迭代和 Kfuncs

在跳入代码之前，先理解怎么实现这个工具的两个内核特征

# BPF 迭代器

一个 BPF 迭代器是一个特定类型的 BPF 程序，内核会重复去调用它，每次迭代都会对某个内核数据结构元素进行一次访问。和 tracepoint 或者 kprobe 不同的是，这两个只能在特定时间产生时触发，而迭代器可以按需来访问内核状态

在进程的网络 namespace（network namespace）中，TCP 迭代器（`SEC("iter/tcp")`）会在触发时遍历所有的 TCP socket。用户态通过读取一个迭代器程序的文件描述符会开始遍历，每次用户态调用 `read()` 系统调用的时候，就会导致内核在这一堆 socket 对象上面去调用你的 BPF callback。当 `read()` 返回 0（EOF）的时候，遍历结束

在调用你的 callback 的时候，是内核来控制遍历、持有合适的锁，所以在读取 socket 状态并且操作它的时候可以视为不存在资源竞争

# Kfuncs

Kfuncs 是针对 BPF 程序的一种机制，用来直接调用特定的内核函数。和之前 ABI 固定不变（*译者注：可理解为函数签名不变*）的 BPF helper 函数相比，Kfuncs 是 BPF 可以直接调用的普通的内核函数（*译者注：原来的 helper 函数可类比用户态通过系统调用进入内核，BPF 程序也通过 helper 函数进入内核。而 Kfuncs 是直接在 BPF 程序上进入内核，没有中间商*）。Kfuncs 因此可以做一些 helper 函数不能做的事，比如在一个复杂业务中直接修改内核状态

这个 `bpf_sock_destroy` Kfuncs，随着 Linux 6.5（详见 `4ddbcb886268af8d12a23e6640b39d1d9c652b1b` 这个提交记录）引入，允许一个运行在迭代器上下文的 BPF 程序强制关闭一个 socket 对象。内核随后会执行完整的协议层面的销毁，从哈希表中移除这个 socket，以合适的方式发送 FIN/RST，然后释放资源。这些都是同步进行的，当这个 Kfuncs 返回的时候，对应的 socket 对象就被销毁了

# 这个工具的原理

这个 `tcp_quarantine` 工具将上述两个特征合并到一个特定的工作流中：

1. 用户态指定一个远端的 IPv4 地址和端口。默认执行的是 dry-run（试运行），只预演、不实际生效；若要进入 apply mode（应用模式），还需要提供一个本地 IPv4 地址和端口，并从试运行输出中复制该地址和端口
2. BPF 程序用这些参数来加载，嵌入其只读数据部分
3. 用户态打开一个迭代器文件描述符，然后从中读取数据，这会触发内核在所有 TCP socket 上调用一次 BPF callback
4. 对于每个 socket 对象，BPF callback 会检查这是否一个 IPv4 地址？是否处于 ESTABLISHED 状态？是否匹配特定的远端地址和端口？如果在 apply mode，是否还匹配本地地址和端口？
5. 一旦 socket 匹配，就会输出到终端并开始累计，一旦五元组匹配就会调用 `bpf_sock_destroy`
6. 在遍历完成之后，用户态会从 BPF 程序的 BSS 段读取统计信息然后输出结果

最后一轮匹配和销毁都在同一个迭代器 callback 中通过同一个套接字完成。dry-run 和 apply mode 是分开遍历的，所以 TCP 连接可能在它们之间消失；在这种情况下，apply mode 会安全报告 `matched=0`

# 代码实现

实现分为 3 个源文件：一个共享的头文件定义了用于统计的数据结构，一个定义执行实际遍历和销毁的 BPF 程序，最后一个定义用来编排（orchestrate）所有事情的用户态加载器

# 统计信息

`tcp_quarantine.h` 定义了 BPF 程序在遍历期间进行更新的计数器，随后由用户态进去读取：

```c
/* SPDX-License-Identifier: (LGPL-2.1 OR BSD-2-Clause) */
#ifndef __TCP_QUARANTINE_H
#define __TCP_QUARANTINE_H

struct quarantine_stats {
	unsigned long long scanned;
	unsigned long long established;
	unsigned long long matched;
	unsigned long long destroyed;
	unsigned long long failed;
};

#endif /* __TCP_QUARANTINE_H */
```

这 5 个计数器从前往后分别用来跟踪已经检查过的 socket 对象总数，已经建立的 IPv4 连接总数，已经匹配的五元组 socket 对象总数，已经成功销毁的 socket 对象总数（只有在 apply mode 生效），以及 `bpf_sock_destroy` 调用失败的次数

# BPF 迭代器程序

`tcp_quarantine.bpf.c` 是内核态代码，`SEC("iter/tcp")` 段名注解（annotation）告诉加载器这是一个 TCP 迭代器程序：

```c
// SPDX-License-Identifier: GPL-2.0
#include "vmlinux.h"
#include <bpf/bpf_core_read.h>
#include <bpf/bpf_endian.h>
#include <bpf/bpf_helpers.h>
#include "tcp_quarantine.h"

#define AF_INET 2
#define TCP_ESTABLISHED 1

char LICENSE[] SEC("license") = "GPL";

const volatile __u32 target_addr;
const volatile __u16 target_port;
const volatile __u32 target_local_addr;
const volatile __u16 target_local_port;
const volatile bool apply;

struct quarantine_stats stats;

extern int bpf_sock_destroy(struct sock_common *sock) __ksym;

SEC("iter/tcp")
int quarantine_tcp(struct bpf_iter__tcp *ctx)
{
	struct sock_common *sk = ctx->sk_common;
	struct seq_file *seq = ctx->meta->seq;
	__u32 dst_addr, local_addr;
	__u32 dst_host, local_host;
	__u16 dst_port;
	__u16 local_port;
	__u16 family;
	__u8 state;
	int err;

	if (!sk)
		return 0;

	stats.scanned++;
	family = BPF_CORE_READ(sk, skc_family);
	state = BPF_CORE_READ(sk, skc_state);
	if (family != AF_INET || state != TCP_ESTABLISHED)
		return 0;

	stats.established++;
	dst_addr = BPF_CORE_READ(sk, skc_daddr);
	dst_port = BPF_CORE_READ(sk, skc_dport);
	if (dst_addr != target_addr || dst_port != bpf_htons(target_port))
		return 0;
	local_addr = BPF_CORE_READ(sk, skc_rcv_saddr);
	local_port = BPF_CORE_READ(sk, skc_num);
	if (apply && (local_addr != target_local_addr ||
		      local_port != target_local_port))
		return 0;

	stats.matched++;
	local_host = bpf_ntohl(local_addr);
	dst_host = bpf_ntohl(dst_addr);
	BPF_SEQ_PRINTF(seq,
		       "MATCH local=%u.%u.%u.%u:%u remote=%u.%u.%u.%u:%u\n",
		       local_host >> 24, (local_host >> 16) & 0xff,
		       (local_host >> 8) & 0xff, local_host & 0xff, local_port,
		       dst_host >> 24, (dst_host >> 16) & 0xff,
		       (dst_host >> 8) & 0xff, dst_host & 0xff, target_port);
	if (!apply)
		return 0;

	err = bpf_sock_destroy(sk);
	if (err)
		stats.failed++;
	else
		stats.destroyed++;

	return 0;
}
```

来一段段看关键代码：

**配置变量**：5 个 `const volatile` 变量在程序只读数据段（`.rodata`）保存了远端 endpoint 信息、本地 endpoint 信息（可选）和 apply mode 启用标识。用户态在打开 skeleton（*译者注：内核态程序编译出来之后被称为 skeleton*）之后，在加载内核态程序之前，会把数据写入这些变量。eBPF 校验器会在 `apply` 为假时禁止访问后续的匹配与销毁逻辑

**Kfunc 声明**：`extern int bpf_sock_destroy(struct sock_common *sock) __ksym;` 这一行将 `bpf_sock_destroy` 声明为一个外部的内核符号。`__ksum` 注解告诉加载器在加载阶段通过查找内核符号来解析

**CO-RE 方式访问**：`BPF_CORE_READ(sk, skc_family)` 使用了 BTF（BPF Type Format）信息来读去 socket 结构体中的 `skc_family` 字段。这是 CO-RE（Compile Once, Run Everywhere）机制的一部分：编译出来的 BPF 程序包含一些加载器嵌入的重定向信息，这些信息来自于当前内核的 BTF 数据。那么从某个内核版本编译出来的 BPF 程序，也可以在其他内核版本中运行，即使不同版本的内核中数据结构字段偏移不一致

**处理网络字节序**：远端和本地地址使用了网络字节序（`inet_pton()` 返回的）。远端 `skc_dport` 也是网络字节序，这就可以与 `bpf_htons(target_port)` 进行比较，但本地 `skc_num` 已经是主机字节序了

**渐进式过滤**：callback 一开始计算所有 socket 对象数量（`scanned`），然后计算已经建立的 IPv4 的 socket 对象数量（`established`），然后是匹配远端的。dry-run 以 `MATCH local=... remote=...` 的格式输出每个候补结果，apply mode 在累加 `matched` 或者销毁资源前，会继续检查这些候补结果。这里不能销毁匹配远端的数据，这是有意为之的

# 用户态加载器

`tcp_quarantine.c` 负责命令行参数解析，BPF 程序生命周期管理，以及输出结果：

```c
// SPDX-License-Identifier: (LGPL-2.1 OR BSD-2-Clause)
#include <arpa/inet.h>
#include <bpf/bpf.h>
#include <bpf/libbpf.h>
#include "tcp_quarantine.skel.h"

static struct {
	const char *remote_argument;
	const char *local_argument;
	bool apply;
} env;

struct endpoint {
	struct in_addr address;
	unsigned int port;
	char text[INET_ADDRSTRLEN + 7];
};

/* Argument validation and endpoint parsing are omitted here. */
static int parse_args(int argc, char **argv);
static int parse_endpoint(const char *value, struct endpoint *endpoint);

static int run_iterator(struct bpf_program *program)
{
	struct bpf_link *link;
	char buffer[4096];
	int iter_fd, length;

	link = bpf_program__attach_iter(program, NULL);
	iter_fd = bpf_iter_create(bpf_link__fd(link));
	while ((length = read(iter_fd, buffer, sizeof(buffer))) > 0)
		fwrite(buffer, 1, length, stdout);

	close(iter_fd);
	bpf_link__destroy(link);
	return length < 0 ? -errno : 0;
}

int main(int argc, char **argv)
{
	struct tcp_quarantine_bpf *skel;
	struct endpoint remote = {}, local = {};

	parse_args(argc, argv);
	parse_endpoint(env.remote_argument, &remote);
	if (env.apply)
		parse_endpoint(env.local_argument, &local);

	skel = tcp_quarantine_bpf__open();
	skel->rodata->target_addr = remote.address.s_addr;
	skel->rodata->target_port = remote.port;
	skel->rodata->target_local_addr = local.address.s_addr;
	skel->rodata->target_local_port = local.port;
	skel->rodata->apply = env.apply;

	tcp_quarantine_bpf__load(skel);
	run_iterator(skel->progs.quarantine_tcp);

	printf("SUMMARY mode=%s matched=%llu destroyed=%llu failed=%llu\n",
	       env.apply ? "apply" : "dry-run",
	       skel->bss->stats.matched,
	       skel->bss->stats.destroyed,
	       skel->bss->stats.failed);
	tcp_quarantine_bpf__destroy(skel);
}
```

代码逻辑如下：

1. **打开 skeleton**：`tcp_quarantine_bpf__open()` 解析内嵌的 BPF 中间文件（`.obj`）但此时还不会加载到内存
2. **配置参数**：我们将远端的 endpoint 信息、本地可选的 endpoint 信息和 apply mode 是否启用的标识，在调用 `load()` 之前写入了 `skel->rodata->*`
3. **加载程序**：`tcp_quarantine_bpf__load()` 将 BPF 程序加载到内核。校验器运行时，会将 BTF 重定向信息嵌入进去，并且解析 Kfuncs 符号
4. **运行迭代器**：`run_iterator()` 负责绑定程序，然后创建一个迭代器文件描述符，最后从中读取数据直至遇到 EOF。这个读取循环会驱动内核在每个 TCP socket 上调用我们的 BPF callback
5. **读取结果**：在遍历结束的时候，我们从 `skel->bss->stats` 中读取统计信息。BSS 段会自动进行内存映射（memory-mapped），所以这些读取操作只是访问了共享内存

内核态迭代器 callback 用 `BPF_SEQ_PRINTF` 写入每个候补结果。而用户态的 `read()` 循环将这些迭代器输出拷贝到标准输出（stdout），当然这是 dry-run 的逻辑。实际的汇总结果还是来自 BSS 段

# 网络 namespace 边界

当用户态进程触发 TCP BPF 迭代器时，迭代器会在网络 namespace 中遍历所有 socket 对象，这个时候什么能做什么不能做有一个很重要的边界在这里。工具只能看见也只能操作它自己网络 namespace 中的连接

如果你需要在一个容器或者一个 namespace 中关闭连接，首先要通过 `nsenter` 进入特定的 namespace：

```shell
sudo nsenter --net=/proc/<target-pid>/ns/net -- ./tcp_quarantine \  
203.0.113.99:443
```

这里 `<target-pid>`  是目标网络 namespace 任意进程的 PID，`--net` 标识只修改网络 namespace 而不修改挂载 namespace，所以这个工具才可以访问网络

# 应用能看见什么

当 `bpf_sock_destroy` 销毁一个 socket 对象时，内核会执行协议层面的关闭。应用能看到的具体错误，取决于被销毁的是连接的哪一端，以及它接下来尝试执行什么操作：

- Linux 上游的 TCP 自测套件（Linux selftest）期望客户端收到 `ECONNABORTED`，期待服务端收到 `ECONNRESET`
- 在 `SIGPIPE` 信号中写会产生 `EPIPE`
- 具体行为会根据内核版本和操作的时间而有所不同

将任何这些结果视作应用态关闭连接的证据，但需要通过应用与内核版本来确定具体的行为

# 构建与运行

构建工具：

```shell
cd src/51-tcp-quarantine
make clean
make -j2
```

**dry-run 模式**（默认）可以产生遍历结果，除此之外什么事情都不会做

```shell
sudo ./tcp_quarantine 127.0.0.1:42063
```

将其中一个 `MATCH` 行包含的本地 endpoint 复制到 apply mode，这样就可以关闭由这四元组指定的连接了：

```shell
sudo ./tcp_quarantine --apply 127.0.0.1:55490 127.0.0.1:42063
```

命令行工具 usage 如下：

```shell
Usage: ./tcp_quarantine [--apply LOCAL_IPV4:PORT] REMOTE_IPV4:PORT [--verbose]

Options:
  -a, --apply IPv4:PORT   local endpoint selected from dry-run output
  -v, --verbose           print libbpf diagnostics
  -h, --help              show this help
```

# 测试场景

试想一个服务有两个到同一远端地址的存活连接。普通的 dry-run 将这两个候补信息都输出出来，当你将一个本地 endpoint 复制到 apply mode 时，此时只会选择其中一个连接：

```shell
MATCH local=127.0.0.1:55490 remote=127.0.0.1:42063
MATCH local=127.0.0.1:55494 remote=127.0.0.1:42063
SUMMARY mode=dry-run remote=127.0.0.1:42063 scanned=8 established=6 matched=2 destroyed=0 failed=0
MATCH local=127.0.0.1:55490 remote=127.0.0.1:42063
SUMMARY mode=apply remote=127.0.0.1:42063 local=127.0.0.1:55490 scanned=7 established=5 matched=1 destroyed=1 failed=0
```

输出中 socket 数量和端口完全不相等。但重要的是，dry-run 列出了所有远程信息而不做任何事，apply mode 除了输出 `matched=1 destroyed=1` 外，还保留了另一个 socket 对象不变

# 运行要求

内核：Linux 6.5+（这个时候才引入 `bpf_sock_destroy`）
BTF：需要（`CONFIG_DEBUG_INFO_BTF=y`）
内核配置：
```shell
CONFIG_BPF=y
CONFIG_BPF_SYSCALL=y
CONFIG_BPF_JIT=y
CONFIG_BPF_EVENTS=y
CONFIG_DEBUG_INFO_BTF=y
CONFIG_INET=y
CONFIG_PROC_FS=y
```
BPF JIT：必须开启。通过 `CONFIG_BPF_JIT_ALWAYS_ON` 编译的内核是不存在运行时信息的
架构：在 x86_64 通过测试
权限：需要超级用户


如果加载失败了，工具会输出内核错误以及一个运行要求的检查列表，帮助你诊断问题

# 总结

这个教程展示了怎样使用 BPF 迭代器，以及使用 `bpf_sock_destroy` Kfuncs 来精确地终止一个特定的 TCP 连接。不像杀进程、防火墙规则或者用户态 RST 注入，这种方法可以：

- 在看见 socket 与操作 socket 之间自动工作，不存在资源竞争
- 不需要猜测 TCP 序列号
- 不会影响相同进程中不相关的流量
- 不受加密隧道或异常网络配置的影响

工具使用完整的 IPv4 四元组作为它安全关闭连接的依据。可能未来会扩展 IPv6、进程/cgroup 属性、多 namespace 编排支持，甚至向威胁情报系统投喂数据，但更广泛的通配符依据就超出了本教程的范围

> 为了学习更多 eBPF 知识，可以访问我们的 [教程仓库](https://github.com/eunomia-bpf/bpf-developer-tutorial) 或者我们的 [网站](https://eunomia.dev/tutorials/)

引用资料如下

- [`bpf_sock_destroy` 的内核提交记录](https://github.com/torvalds/linux/commit/4ddbcb886268af8d12a23e6640b39d1d9c652b1b)
- [上游 Linux 源码的 sock_destroy 自测套件（BPF 程序端）](https://github.com/torvalds/linux/blob/master/tools/testing/selftests/bpf/progs/sock_destroy_prog.c)
- [上游 Linux 源码的 sock_destroy 自测套件（用户态测试端）](https://github.com/torvalds/linux/blob/master/tools/testing/selftests/bpf/prog_tests/sock_destroy.c)

