---
title: GRO，GSO，TSO，LRO —— Linux 内核是怎么作弊的（译文）
date: 2026-12-02 20:08:14
excerpt: 介绍 Linux 内核的 GRO、GSO、TSO、LRO 卸载机制，以及 XDP 程序为何要了解它们
tags: translation
---

> 原文地址：[GRO, GSO, TSO, LRO — How the Linux Kernel Cheats](https://medium.com/@nishujangra27/gro-gso-tso-lro-how-the-linux-kernel-cheats-bd715defe9ea)

这是 **Linux 网络协议栈** 系列第三篇，[Medium](https://medium.com/@nishujangra27/list/linux-networking-stack-66220ca6e5a3) 有之前的文章

在万兆网络环境中，每个数据包以 1500 字节 MTU 为单位，NIC 大概每秒钟向 CPU 转发 83 万个。每个数据包都需要分配 `sk_buff`、解析首部、进行 conntrack 的查找、进行路由决策、封装 socket 对象。把这些工作摞起来之后，你实际上不是在跑一个服务器，而是在执行一个偶尔会做一些服务器相关工作的包处理循环

内核实际上无法每秒在协议栈上为每个 CPU 处理约 83 万次所有数据包的遍历，所以只能作弊了

GRO，GSO，TSO 和 LRO 就是它的手段。这让内核（或者 NIC 硬件）批量工作以便每秒钟不需要真正耗费约 83 万次遍历每个数据包，取而代之减少到约 2 万次。但仍保证在网线这里依然是单独的 1500 字节的帧，就像内核什么事都没做

本文主要讨论这种作弊是如何运作的，在哪些情况下会失效，以及在你编写 XDP 程序时为什么这点尤为重要

# 核心思想
本文谈及的每种 offload 机制（*译者注：中文语料库一般译为 "卸载"，我认为有点让人摸不着头脑了，这里本意是把 Linux（软件）负责的工作 "放权" 给一个专用的硬件负责，因此后文 offload 不译*）均是同一个视角下的变种：**瓶颈是 per-packet 开销，而不是 per-byte 开销**

`sk_buff` 的分配涉及：所有数据包首部的解析逻辑、查找 conntrack 状态、构造一个 socket 对象 —— 所有这些开销都是每个数据包产生一次，而不是每个字节产生一次。如果你可以让每个数据包携带更多的字节数量，那么你就可以减少这里的 per-packet 开销

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*Zxlv3RRrldWT182ygYYMmA.png)

注意：网线上仍然发送了一个 1500 字节的数据包，offload 不会改变网络上的传输介质，只是在软件层面上决定了什么时候、在哪里对一个数据包进行分段（segmentation）与合并（coalescing）

# TSO——TCP Segmentation Offload
TSO 是发送端进行的事情，它将分段从内核转移到让 NIC 硬件负责

假设你的应用层程序调用 `write(fd, buf, 65536)` —— 将 64KB 写入一个 TCP socket

没有 TSO 的时候，内核 TCP 层会调用 `tcp_write_xmit()`，这会遍历整个发送缓冲区，然后构造 43 个单独的 MSS 大小的帧（MSS 在 IPv4 上通常是 1460 字节）。每个帧都会在前面封装一个 TCP 首部、一个 IP 首部，然后写入驱动的 TX ring。驱动再一个一个帧地转发给 NIC，因此最终一个 `write()` 会对应 43 个网络上单独的帧

有 TSO 的时候，内核向 NIC 提交整个 64KB 的缓冲区，整份数据只带一个 TCP 首部。由 NIC 负责将它拆分为 43 个 MSS 大小的帧，并为每个片段标记正确的序列号、校验和以及 IP 长度

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*DHSrIvss7Ha9tOSA6FDcAA.png)

内核构造数据包首部仅耗费一次开销，而 NIC 作为候补，由硬件来完成这轮数据包分包

**这意味着**：在发送路径上的 CPU 开销被极大地减少。一批 TCP 流量的单个 `sendfile()` 或 `write()` 可能会产生成百上千个网络上传输的数据包，与此同时内核的操作并不多，NIC 的分包引擎和 CPU 是同时运行的

**前提条件**：NIC 必须支持 TSO。大部分现代 NIC（Intel i40e，Mellanox mlx5，Broadcom bnxt）都是，可以通过：

```shell
ethtool -k eth0 | grep -i segmentation
```

```shell
tcp-segmentation-offload: on
generic-segmentation-offload: on     ← GSO fallback (see below)
```

**TSO 和 XDP**：这里两个机制有一些大部分人都会忽略的交互细节。XDP 操作原始 DMA 帧 —— NIC 直接将一个 1500 字节（或更小）的帧转发给 XDP。TSO 发生在发送路径而不是接收路径，所以 TSO 不会影响 XDP 在 ingress 接收到的帧。但如果你使用 `XDP_TX` 或者 `XDP_REDIRECT` 来发送数据包，你仍然构造着一个单独的数据包 —— TSO 管理不到这个地方，也就是说你是去了免费的数据包拆包功能。如果你在一个大规模环境下用 XDP 去做包转发的技术，你要意识到这一点

# GSO —— Generic Segmentation Offload
GSO 是 TSO 软件层面的替换方案。不是所有 NIC 都支持 TSO，并且对于 TCP 以外的协议，TSO 也起不到作用。因此 GSO 的出现可以解决这两种场景的问题

还是同样的 64KB `write()`，使用 GSO 的情况下，内核仍然在内部将数据保存为一个非常大的超级帧，也是推迟到后面进行拆包 —— 但这次不是把工作交给 NIC 硬件，而是内核自己来做。在发送路径尽可能最后面的地方进行拆包，但比驱动调用 `ndo_start_xmit()` 要早

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*SvtZ4teLjOFjAH2Vbj0wXA.png)

**关键的视角**：TC、Netfilter 和其他协议栈组件看到的都是同一个 SKB，而不是 43 个。数据面路径分布着不同的层次，单向走完一次数据面路径，构造 SKB 的开销仅产生一次。而数据包拆包发生在后面，大概是数据面路径的最后

GSO 对协议栈剩余部分是完全透明的。一个 `nftables` 规则在处理一个批次的流量时，计算数据包个数时看见的只是一个 "数据包" 而不是 43 个。所以当你在编写防火墙规则时你要意识到这件事，你看到的计数是 GSO 拆包之前的，而不是实际在网线上传输的数据包计数
 
**GSO 能够比 TSO 覆盖更多协议**：GSO 可以支持 UDP（UFO，但现在已弃用）、隧道协议（GRE、VXLAN、GUE），甚至通过 `sbk_gso_segment()` 实现自定义协议的 offload，而 TSO 仅支持 TCP

# GRO —— Generic Receive Offload
GRO 是 GSO 的对应机制，工作在接收端。它在 NAPI 轮询循环中运行，在将入站流量转发给协议栈之前，将其中属于同一个 TCP session 的所有数据包合并为一个单个的大 SKB

没有 GRO 的时候，来自同一个 TCP session 的 43 个 TCP 帧直接构造了 43 个 SKB 而进入协议栈 —— 对应着 43 次 conntrack 查找、43 次 socket 对象的构造、43 次中断唤醒。有 GRO 的时候，这些 43 个数据包会在 NAPI 轮询循环中合并为一个 SKB，最终协议栈看到的是一个大的 SKB

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*9KWiIGpaEY_lQsSZRF7-ag.png)

合并发生在 IP/TCP 层 —— GRO 检查这些 IP 地址、端口、TCP 序列号 以及 TCP 标识是否保持一致，它不会合并那些顺序不对的或者来自其他 session 的数据包

**GRO 在哪里运行**：在 NAPI 里面，在 `build_skb()` 将数据包转发给协议栈之前。实际上这种描述稍微有点不准确 —— GRO 内部使用 SKB，但重点是它运行在 NAPI 的轮询循环中，即在 TC 和 Netfilter 看到数据包之前

**GRO 和 XDP**：对于任何开发 XDP 程序的人来说都是十分重要的问题

数据面路径上，XDP 在 GRO 之前。XDP 程序可以看到一个单独的原始数据包，而不是经 GRO 合并后的超大数据包。还是前面那个 10 Gbps 网络的例子，对于每个 1500 字节的数据包来说，43 个独立的数据包每次进入系统都会触发 XDP 程序，之后才是 GRO 将它们合并为一个 SKB

这是有意这样设计的，XDP 的价值在于在接收入 ingress 的最前面运行，比任何合并要早。你不能两者兼得 —— 早运行是可以让 XDP 足够快，但同时也意味着你会看到原始的数据包（可能需要自己手动解包）

实际意义在于：如果你正在 XDP 上面解析 TCP 数据包，那么你实际上是在解析每个 1500 字节的数据包，而不是合并后的一个 TCP 流。对于基于首部的过滤（IP 拦截、端口匹配等），这无关紧要。但对于更深层次的数据包 payload 检索，意味着需要完全看见应用层的消息，此时 XDP 就不是一个正确的绑定点

**GRO 和 conntrack**：conntrack 发生在 GRO 之后，它看见的是合并后的超大 SKB，而不是单独的一个数据包。在 10 Gbps 网络环境中，connntrack 相比不带 GRO 时，仅仅做了 1/43 的工作。这是 GRO 对于防火墙性能的最大的意义 —— 没有它，按网线一样的速率接收数据包时 conntrack 将极大地占用着 CPU 资源

# LRO —— Large Receive Offload

LRO 是 GRO 的硬件版本。不同于在 NAPI 轮询循环（软件）中合并数据包，NIC 硬件会将入站的 TCP 数据包提交到驱动之前，将其合并起来

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*C0G97UXyOMeRxvUle-MbJA.png)

LRO 听起来比 GRO 好得多，并且对于一个来自纯粹的客户端环境（而不是路由器之类）的单独 TCP session 来说，吞吐量还可以稍微提高一些 —— 因为 NIC 只进行一次 DNA 写而不是 43 次，但也只有这种单个 session 才是 LRO 不出问题的唯一场景。当存在多个 TCP session 时，LRO 必须从不同连接中合并数据包，这会使用硬件固化的电路逻辑，这个逻辑不理解路由表、TTL 或者内核状态。它通常得到一个错误的结果以至于内核根本不信任它，问题就出在正确性上面

LRO 在 NIC 层面合并 TCP 数据包，这发生在内核看见数据包之前，意味着：
- 路由决策的目标对象是合并之后的大数据包，而不是单独每个数据包。如果你正在做 IP 转发，LRO 会违背这个规则 —— 你需要在携带完整初始首部的每个数据包上面做转发
- 一些匹配 IP ID、TTL、或者 TCP 标识的包过滤规则可能会产生错误的结果，因为 LRO 已经合并了数据包，并且会丢失原来每个数据包携带的信息
- 如果 LRO 已经压缩了数据包的序列号等信息，则 TSO 在重传时，可能会产生错误的行为

基于以上原因，**LRO 在大多 Linux 发行版上默认是关闭的**，而 GRO 才是开启的。GRO 更保守一点 —— 它在合并数据包之前会验证更多的不变量，它在软件层面去合并，这都在内核的限制之下

以下命令用于检查和配置：
```shell
ethtool -k eth0 | grep -i large-receive
```

```txt
large-receive-offload: off ← usually off, correctly
```

如果你正在运行一个纯粹的客户端（而不是路由器），LRO 可以在面对大批量 TCP 流量时重新开启，以获得最大的吞吐量 —— 但你首先要进行评审，并且在你自己特定的工作负载中测试。而对于任何做 XDP 转发的工作来说，LRO 都应该保持关闭

# UFO —— UDP Fragmentation Offload

这里简短提及是因为历史上它曾出现过：UFO 是和 TSO 等价的 UDP 版本 —— NIC 也会对一个巨大的 UDP 数据包进行 IP 分段。它从 Linux 4.14 内核之后被移除，因为它会导致非常多正确性问题，涉及路由和 IP ID tracking 等。如果你在就文档看到了这个概念，可以忽略了。GSO 也可以在软件层面处理 UDP 协议，还更安全

# 这些机制怎么协同工作

这里是一幅全景图，包括发送和接收两个数据面路径：

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*W8PpWQfE52QcBf8npZe9Ig.png)

这个图是故意画得对称的。GSO/TSO 拆分发生在发送端以减少内核的 per-packet 开销，GRO/LRO 合并发生在接收端也是同理。对于大批量的 TCP 流量，结果就是，内核操作了一个 64 KB 的内存大块，而不是 1500 字节的每个数据包 —— 即使从网线上发送/接收的就是 43 个 1500 字节的数据包

# 校验和

Offload 和校验和是紧密联系的，但值得分开来理解

TCP 和 UDP 携带了首部和 payload 的校验和，为每个数据包（特别是在 10 Gbps 网络环境中）做校验和计算会带来非常大的开销。NIC 硬件可以用硬件芯片（TX 校验和 offload）来计算，或者验证它们之前分发给驱动（RX 校验和 offload）

```shell
ethtool -k eth0 | grep checksum
```

```shell
tx-checksumming: on  
tx-checksum-ipv4: off [fixed]  
tx-checksum-ip-generic: on  
rx-checksumming: on
```

当启用 TSO 时，NIC 单独为每个它生成的已经拆分好的数据包计算校验和 —— 内核会为它分配一个庞大的缓冲区，然后 NIC 会给每个 1500 字节的数据包加上正确的校验和。当 GSO 做软件数据包拆包的时候，内核必须自己计算校验和（或者通过 `skb->ip_summed` 将这项工作委托给 NIC）

在 XDP 场景下，这种相互影响不容忽视：如果你在 XDP 程序中修改了数据包的数据，并且返回 `XDP_TX` 或者 `XDP_REDIRECT`，那么你就需要自己重新计算校验和。因为 NIC 的 RX 校验和 offload 已经运行了一次 —— 它仅针对最原始的数据包。你的修改让校验和失效了，然后 NIC 也不会重新计算它。因此用 XDP 重写了数据包而不更新校验和会导致流量损坏

这就是引入 XDP 的帮助函数 `bpf_csum_diff()` 的意义

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*UQhA6ccPLDCg59k_sKbUpQ.png)

# 实用命令
**查看所有 offload 配置**：
```shell
ethtool -k eth0
```

**查询命令主要关注以下属性**：
```plain
tcp-segmentation-offload: on ← TSO  
generic-segmentation-offload: on ← GSO (software fallback)  
generic-receive-offload: on ← GRO (almost always want this on)  
large-receive-offload: off ← LRO (usually want off)  
rx-checksumming: on  
tx-checksumming: on
```

**禁用 GRO（虽然没什么理由要这么做，但调试可能用得上）**：
```shell
ethtool -K eth0 gro off
```

GRO 禁用时，你将会看到你的协议栈真实的 per-frame 速率。这个数值比 per-package 会更高 —— 如果禁用后 CPU 变得满载，这就说明 GRO 确实非常有用

**验证 GRO 真的在合并数据包**：
```shell
ethtool -S eth0 | grep -i gro
```

在一个支持 GRO 的驱动（e40e，mlx5）上，你将会看到 `rx_gro_packets` 和 `rx_gro_merged` 两个计数器。如果 `merged` 接近 0，说明 GRO 没有找到可以合并的流量 —— 这在流量分布频繁切换时很常见

# 为什么 XDP 程序需要知道这些

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*LZeOtcsBKHVc_nAbsTi7dA.png)

XDP 开发者走出入门示例后最容易踩坑的两件事包括：

## 1. 你看见的是网线上的数据包，而不是合并后的数据包

一个 10 Gbps 环境中的 TCP session 中，相比于你期待应用层的接收速率，调用你的 XDP 程序的次数可能会多 43 倍，把这个成本算进你的设计里。如果你的 XDP 程序在每次调用的时候都要做一次 eBPF map 查找，那么就是 43 次查找

一个 10 Gbps 环境中的 TCP session 中，相比于你期待应用层的接收速率，调用你的 XDP 程序的次数可能会多 43 倍，把这个成本算进你的设计里。 如果你的 XDP 程序在每次调用的时候都要做一次 eBPF map 查找，那么每形成一个 GRO 对应的内存块，就是 43 次查找。在 10 Gbps、1500 字节 MTU 的条件下，这大约是每秒 80 万次 eBPF map 查找 —— 而且是一条 TCP session 中所有流量。请据此进行设计

## 2. XDP_TX 和 XDP_REDIRECT 不经过 TSO

当你在 XDP 上重定向或者发送数据包，你看到的是一个独立的原始数据包。NIC 的 TSO 引擎运行在正常的 TX 路径上 —— 当 XDP 直接发送数据包时不会触发。如果你正在用 XDP 实现一个转发器或者代理，并且你想要一个与 TSO 一样的行为（大量的写可以让硬件进行数据包拆包），那么你必须通过 `AF_XDP` 或者在用户态去做，否则在发送端就会为每个数据包引入 CPU 开销

# 总结

![](https://miro.medium.com/v2/resize:fit:1100/format:webp/1*Jz8-107fl9hzR90V6X4icg.png)

模式：每个 offload 都用来减少 per-packet 带来开销的次数。TX 方向上的数据包拆包，RX 方向上的数据包合并，硬件层面的芯片 —— 引入所有这些 offload 都是因为软件协议栈层面在大规模网络环境中 per-packet 会产生一次实打实的吞吐量限制，这个问题不是网络带宽能解决的

XDP 必须在 GRO 前面。XDP 是接收流量最早的绑定点，但这意味着 XDP 开发者需要处理网线上原始的数据包，而协议栈剩余部分（TC、Netfilter、socket）处理 GRO 合并后的数据包。不同的绑定点对应不同的开销与权衡

知道你正位于哪个维度可以帮你决策与设计方案

# 参考资料

- [https://www.kernel.org/doc/html/latest/networking/segmentation-offloads.html](https://www.kernel.org/doc/html/latest/networking/segmentation-offloads.html)
- [https://www.intel.com/content/www/us/en/developer/articles/technical/i40e-large-receive-offload-lro-support-in-linux.html](https://www.intel.com/content/www/us/en/developer/articles/technical/i40e-large-receive-offload-lro-support-in-linux.html)
- [https://lwn.net/Articles/358910/](https://lwn.net/Articles/358910/) —— GRO 介绍

# 喜欢这篇文章吗？

如果你发现对你有帮助，可以考虑 [请我喝咖啡](https://buymeacoffee.com/nishujangra27)（*译者注：这是作者的链接*），这是我更新 Linux、eBPF、安全以系统编程的动力
