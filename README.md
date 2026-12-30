# LA32R 双发射处理器

[本轮实测结果和逐项 IPC](reports/README.md) 给出验收结论。综合加速比低于 8 倍。可复核的数据包括 [计分明细](reports/ipc.csv)、[布局布线后时序](reports/timing_summary.rpt)、[实现资源](reports/utilization.rpt) 和 [Linux 串口输出](reports/uart.txt)。

## 接口和流水线

处理器顶层为 [core_top](src/core_top.sv)。复位入口是 `0x1c000000`，使用 ChipLab 团体赛 32 位 AXI 和中断接口。所有执行逻辑均位于 `src/`。测试台通过层次引用观察两路退休信号，外部 `debug0_wb_*` 端口显示第 0 路。

| 部分 | 设计 |
|---|---|
| 取指 | 每拍最多取 4 条，缓冲 4 个取指包。各块内的 4 个位置独立查询跳转目标，用 7 位局部历史和 2 位模式计数器预测条件分支，返回栈有 16 项 |
| 译码和发射 | 取指与译码间设一级缓冲，4 项队列按序发射，每拍最多两条。分支可与预测路径上的整数或访存指令配对，预测错误时在访存请求前取消第二条指令 |
| 执行和写回 | 双写口寄存器堆用最近写入者选择物理存储体。发射时确定旁路源，后置 ALU 处理包内相关和加载相关。低位乘法并行计算部分积，高位乘法和除法使用独立多拍单元 |
| 特权态 | CSR、精确异常、中断、定时器、LL/SC、两个直接映射窗口、32 项双页 TLB，支持 4 KiB 和 2 MiB 页。特权写入前独立等待一拍确认较老的访存和分支已完成 |
| 缓存 | 32 KiB 指令缓存和 64 KiB 回写数据缓存，均为 4 路、64 B 行。指令行回填中即可返回已到达的指令组。整字写缺失可以直接分配，按字记录有效性，写回时用字节选通保护未写入的字 |
| 访存 | I/D 使用不同 AXI ID。数据读预取识别顺序和交替数据流，限制在 4 KiB 页内。非缓存访问与写回有序执行。IBAR 在重新取指前排空脏数据 |

### 相关指令的处理

对基址寄存器相同且立即数高位相同的两条整字加载，同时计算第一条地址和第二条地址的低 7 位。两条指令的位移差小于 64 字节，因此地址第 6 位不同就能检测所有跨行情况。对齐且命中同一可缓存行时，两个数据 RAM 副本各读一个字，写入同步更新两个副本。跨行或不可缓存时只发第一条请求，再从第二条的 PC 重新开始取指。两条加载分别转发结果，分支的两个操作数可以来自不同的加载。

整数加法后紧跟零偏移访存时，两条指令共享一次地址加法。若第二条访存触发异常，第一条仍可退休。独立的乘法输入寄存器还允许刚完成的加载结果直接转发给 DSP。

条件分支可以使用同一发射包或前一包的加载结果。等数据到达写回级再比较，等待期间禁止紧随其后的指令包修改存储器和特权状态。若实际方向与预测不符，取消年轻指令的写回和新访存请求，使用分别寄存的跳转目标与顺序地址恢复取指。紧随加载的存储还可以在数据缓存查标签时接收写回值。

队列头等待期间，即使源寄存器号不变，生产者也会前移。加载相关检测与后置旁路都使用 `always_comb`，让函数内部读取的生产者信号也能触发重算。分支配对断言只检查未被更老指令取消的有效操作。

除法器每拍并行尝试减去 1、2、3 倍除数，生成两位商。若部分余数拼接接下来的 16 位仍小于除数，直接跳过 8 轮试减。单元测试检查除数为零、负数、溢出以及随机操作数时的值和完成周期。

### 预取和一致性

指令预取只使用 ChipLab 互联的 RAM 窗口。TLB 映射下在当前 4 KiB 页内取数，直接地址和直接映射窗口下允许在对齐的 8 KiB 内扫描。近期有数据总线活动时暂停后台扫描。维护操作等待在途突发完成。

数据读缓冲记录已完成的普通 RAM 传输，另用 64 KiB 直接映射存储保存整字副本。非缓存请求仍经 AXI，副本只用于同物理地址的可缓存行填充。必须有完整 16 个字且物理标签匹配，不能覆盖 L1 已修改的有效字。部分写、写回、缓存维护和复位都会丢弃相关副本。该处理器按竞赛单核系统设计，没有外部 DMA 监听机制。

## 复现

在工程根目录放置完整的 `chiplab/`，本轮使用提交 `a2e11b38bc5c85abb4408a8e0c0f5ce903c7ba31`，包含竞赛程序的预编译 obj 和 Linux 的 vmlinux。已验证工具为 Vivado 2025.2、Verilator 5.020、Icarus Verilog 12.0、LA32 GNU 工具链 v2.0。还需 Bash、Python 3、Git、GNU Make、GCC 和支持 C++20 的 G++。将 `vivado` 和 `loongarch32r-linux-gnusf-*` 加入 PATH。

完整流程可从 [实现记录](reports/timing.csv) 读取提交给 PLL 的频率。所有编译与仿真中间文件放在 `build/` 下。Linux 与竞赛测试同时运行时，独立性能测试最多三路。脚本在时序不合格、输入版本不符或得分低于 8 时返回非零。若仅得分不足，会先导出报告和 bit 流。

```bash
mhz=$(awk -F, 'NR==2 {print $1}' reports/timing.csv)
script/regress.sh "$mhz"
```

也可以单独运行以下步骤。

```bash
verilator --lint-only --top-module core_top src/*.sv
script/unit.sh
script/pipeline.sh $(seq 1 128)
script/extfunc.sh
script/sim.py build func
script/sim.py run func
script/sim.py build perf
script/sim.py run perf -j 4
script/allbench.py
script/sim.py score
script/linux.sh
```

- `unit.sh` 覆盖译码、预测、前端、指令缓存、乘除法、AXI、数据缓存、预取、串联访存和两种特权控制配置。`pipeline.sh` 按给定种子生成指令，在随机 AXI 背压下逐条比对两路退休结果，IBAR 后再检查全部数据内存。128 个种子各自必须覆盖同一行双读、两类重取、错误路径取消未对齐加载、延后比较和加载到存储转发。
- `extfunc.sh` 另测 ChipLab 教学版 EXP=19 的 81 项。在临时副本开启 TEST9，按硬件配置将 WAY 和 OFFSET 设为 4 和 6。竞赛功能测试直接运行发布包的 `nscscc_func/obj/main.bin`。
- `allbench.py` 在合并镜像完成公共启动、首次读取拨码开关之前保存进程状态，以独立子进程执行 20 种拨码值。需要从复位逐个运行合并镜像时用 `script/sim.py run allbench -j 4 --max-cycles 150000000`。两种合并测试都只验功能。
- `linux.sh` 用随包的启动汇编和内核构建 ROM。Verilator 运行相同的 CPU RTL，主机模拟 128 MiB AXI 内存、启动存储和 16550 串口及其中断。测试等待用户态控制台，发送 `uname -a` 和回显命令，要求收到架构字符串和独立的成功行，同时检查中断、TLB 重填、系统调用和用户态退休。日志中的 NAND 和 rcS 提示没有阻止 shell 执行。此验证不包含实物板或 DDR3 电气验证。

## 计分口径

性能仿真使用 ChipLab 竞赛 SoC、Vivado 生成的 AXI 互联、原有 SRAM 延迟和默认配置。保持 `SIMU_USE_PLL=0`、`SIMU_USE_DDR=0`，关闭 `RUN_PERF_NO_DELAY`。测试台将 SRAM 分支中没有驱动的 DDR 初始化完成信号置为就绪，未使用的调试接口保持空闲。CPU 和系统仿真时钟周期分别为 11 ns 和 10 ns。

对每个独立镜像，从反汇编及二进制确定 `get_count()` 调用 SoC 计时器的地址，在对应 `ld.w` 退休时采样累计周期和累计退休指令。按程序顺序计数，区间为左开右闭，包含分支、存储和两路退休。每对读数的时间差还与测试程序写入的 CR1 核对。`stringsearch` 汇总 57 段后相除，其他程序各 1 段。

```text
IPC_i = sum(retired_i) / sum(cpu_cycles_i)
IPC_ratio = exp(sum(log(IPC_i / ref_IPC_i)) / 20)
speedup = IPC_ratio * implemented_cpu_MHz / 33.333
```

`script/sim.py score` 只计算 IPC。`--timing` 模式要求仿真与实现的 RTL、SoC 配置一致，校验原始日志、镜像、时钟、全 SoC 时序和 bit 流。只有正 WNS、非负 WHS 和 100 MHz 系统时钟通过。调试用的 `--no-delay` 输出单独存放，`--mhz` 只给预估值。需要查看各类停顿时，可另跑 `script/profile_perf.py build` 和 `script/profile_perf.py run -j 4`。

## Vivado 工程

`script/vivado.sh` 从 ChipLab 的 Git 提交导出独立工作目录，复制本项目 `src/` 到其中的 `IP/myCPU/`。在 `fpga/nscscc-team/run_vivado` 下执行发布包的 `create_project.tcl`。仅请求改变 `clk_pll` 的 CPU 输出频率，保留原 XDC、综合、实现和 bit 流参数。器件为 `xc7a200tfbg676-2`。功能仿真单独切换到 RUN_FUNC_TEST 配置。

```bash
mhz=$(awk -F, 'NR==2 {print $1}' reports/timing.csv)
script/vivado.sh func "$mhz"
script/vivado.sh perf "$mhz" all
script/vivado.sh impl "$mhz"
```

也可以将 `all` 换成一个或多个程序名，如 `crc32 bubble_sort`。每次调用使用一个独立工程，并顺序运行指定的镜像。完整流程默认运行 Verilator 和 XSim 两套性能仿真。设置 `XSIM_PERF=0` 可跳过较慢的 XSim 性能复核。XSim 报告断言失败时，即使官方测试台在末尾打印了通过标记，脚本也会拒绝该结果。

复核多次实现时，给 `script/evidence.py` 传入一个或多个 `--timing-trial <实现目录>/timing.csv`。每次实现都要能核对源文件、输入清单和布线后报告。所有频点写入 `reports/sweep.csv`，仅以 `--impl` 选择的合格频点计分。多批 XSim 日志可分别传入 `--xsim-perf <性能仿真目录>`，要求覆盖 20 个不同镜像，检查程序打印的 CPU 和 SoC 计数。

命令首行给出各自的工作目录。实现目录内保留 `timing.csv` 和 `fpga/nscscc-team/run_vivado/project/loongson.xpr`。完整流程将 bit 流复制到 `build/release/soc_top.bit`，并在 `build/release/project.txt` 写出实际工程位置。可用 `sha256sum --check reports/manifest.sha256` 核对当前源文件、参考值与 bit 流。

## 性能迭代

下面是开发阶段的独立仿真记录。各行均用同一批 20 个独立镜像和带延迟 SRAM。各轮逻辑不同，实际计分仅使用 [实测结果](reports/README.md) 中能与实现报告配对的一轮。

| 改动 | 20 项 IPC 相对比的几何平均 | stream_copy IPC | inner_product IPC | loop_induction IPC |
|---|---:|---:|---:|---:|
| 初版双发射 | 0.878799 | 0.23644 | 0.56536 | 0.76008 |
| 延后处理部分相关，识别连续访问后再预取 | 1.018133 | 0.28255 | 0.60224 | 0.92921 |
| 流水乘法、分支与 ALU 配对、部分缓存行分配 | 1.270581 | 0.47608 | 1.25220 | 1.36974 |
| 增加连续后置 ALU 之间的旁路 | 1.286604 | 0.47608 | 1.28785 | 1.39265 |
| 流水化取指和特权控制，合并加载与分支 | 1.400704 | 0.79564 | 1.28387 | 1.29933 |
| 局部历史预测、加载到存储转发、基 4 除法 | 1.466708 | 0.86335 | 1.28679 | 1.36601 |
| 分支与访存配对、指令页后台预取 | 1.576723 | 0.93321 | 1.27796 | 1.36446 |
| 调整预取距离，拆分重定向地址选择与加载写回 | 1.618914 | 0.91902 | 1.29854 | 1.36847 |
| 双读、加载转乘法旁路、零偏移地址复用 | 1.653969 | 0.92182 | 1.29856 | 1.38475 |

从第三轮到双读版，`stream_copy` 等待数据侧的周期占比从 47.7% 降至 17.8%，`dhrystone` 在队列空时等待指令侧的周期占比从 48.7% 降至 15.7%。`fireye_C0` 与 `sha` 因相关而无法发射的周期仍各占 26.6% 和 20.5%。[各项停顿计数](reports/profile.csv) 由 `script/profile_perf.py` 生成，计时区间的退休数和周期数与计分仿真逐项核对。分支与访存统计包含推测执行，IPC 只计退休指令。

本轮在一条缓存行内并行读取两个字。按序重取第二条加载可处理跨行和不可缓存地址。该实验增加了第二份数据 RAM、返回数据通路和相关检查。相对单访存优化版，`fireye_A0` 的 IPC 提高 17.31%，`bubble_sort` 从 0.856 提高到 0.920。`inner_product` 的 IPC 几乎不变。实际计分以完整回归且布线满足时序的同一版本为准。

`build/release/la32r.tar.gz` 包含 RTL、测试台、脚本、报告和 bit 流。复现环境中的 ChipLab 源码、工具链、内核和工具生成的完整工程需单独保留。

## 实现检查与边界

已归档布线后的 [DRC](reports/soc_top_drc_routed.rpt) 和 [总线偏斜报告](reports/soc_top_bus_skew_routed.rpt)。Vivado 的 REQP-1839 警告涉及复位信号影响处理器内的 BRAM 控制端口，静态时序结果不能说明异步复位瞬间的行为。处理器复位后重新建立缓存有效位和预取缓冲元数据。另有 DDR3 基础设施的时钟缓冲警告和 DSP 流水级建议。整个验证过程中未修改原工程的复位逻辑或约束。复位和 DDR3 接口仍需在实物板验证。
