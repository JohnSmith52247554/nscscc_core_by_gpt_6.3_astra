# Windows 上板测试 · NSCSCC 团体赛

适用于 ChipLab nscscc-team 的 XC7A200T-FBG676-2 开发板、100 MHz 板载时钟和对应的 DDR3 接线。先确认开发板型号和引脚与竞赛板一致。脚本通过 JTAG 临时配置 FPGA 并覆盖 DDR3 中的测试程序，断电后需重新下载，不写 Flash。

| 处理器 | bit 流 | CPU 主频 | 系统计时器 | WNS | WHS |
|---|---|---:|---:|---:|---:|
| 自研核 | ours.bit | 137.500 MHz | 100 MHz | +0.009 ns | +0.051 ns |
| OpenLA500 | openla500.bit | 33.333 MHz | 100 MHz | +0.965 ns | +0.055 ns |

## 自动跑两核和 20 个测试

1. 在 Windows 安装支持 Artix-7 的 Vivado 和 JTAG 驱动。建议使用生成 bit 流的版本 2025.2。完整解压 ZIP，例如解压到 D:\nscscc-board。请保留同名 .ltx、两个 Tcl 和 inst_data.bin 在同一可写目录。
2. 连接一块竞赛板的 JTAG，拨码先全部拨下，给板上电，松开复位键。关闭占用同一 JTAG 的其他 Vivado 会话。
3. 在 Vivado 命令提示符中执行以下命令。运行期间不要拨动开关、按复位或断电。

```bat
cd /d D:\nscscc-board
vivado -mode batch -source measure_board.tcl -tclargs both
```

也可以打开 Vivado，在 Tcl Console 中执行以下两行，无需创建工程。路径用正斜杠。

```tcl
source {D:/nscscc-board/measure_board.tcl}
::nscscc::compare
```

脚本先配置 OpenLA500，再配置自研核。每次都加载对应的 bit 和探针，通过 JTAG AXI 将官方 allbench 写入 DDR3 的 0x1C000000 起始地址。先将处理器保持在复位状态，491224 字节全部读回校验成功后释放复位。随后按照 ChipLab 的 vio.tcl 用虚拟拨码和复位逐项启动，检查两组双色灯的通过标志，并切换读取 SoC 和 CPU 计数。

结果保存在脚本旁的 results-年月日-时分秒 目录。openla500.csv 和 ours.csv 每项保留十进制、十六进制计数。两边全部通过后生成 speedup.csv，最后一行 geomean 为上板综合加速比。每项计算 OpenLA500 的 SoC 计数除以自研核的 SoC 计数，20 项等权取几何平均。每个 SoC tick 为 10 ns，结果已包含主频差异，不能再乘频率比。

## 只烧录一颗核，手工拨码

在同一目录下按需执行其中一条。先跑完一颗再切换到另一颗，每次切换都会重新配置 FPGA 和 DDR3。

```bat
vivado -mode batch -source program_board.tcl -tclargs ours
vivado -mode batch -source program_board.tcl -tclargs openla500
```

用 GUI 时先执行 `source {D:/nscscc-board/program_board.tcl}`，再执行 `::board::program ours` 或 `::board::program openla500`。

- 等待 `Allbench verified`。将最左侧 SW7 拨上，显示 100 MHz SoC 计数。右侧五位按下表选择测试，拨上为 1，拨下为 0，最右位是最低位。选好后按一下板载复位，切换下一项后也要复位。
- 等待两组双色灯通过且八位数码管稳定，再记录十六进制值。SW7 拨下可以查看 CPU 计数，切换显示时无需复位。重新拨上 SW7 后再记录用于算加速比的读数。
- 按键复位会从 VIO 切回物理开关。若只用 Hardware Manager 手工加载 bit，还需要下载程序到 DDR3。直接运行上面的 Tcl 会完成这两步。

| 序号 | 右侧五位 | 测试 | 序号 | 右侧五位 | 测试 |
|---:|:---:|---|---:|:---:|---|
| 1 | 00001 | bitcount | 11 | 01011 | fireye_A0 |
| 2 | 00010 | bubble_sort | 12 | 01100 | fireye_B2 |
| 3 | 00011 | coremark | 13 | 01101 | fireye_C0 |
| 4 | 00100 | crc32 | 14 | 01110 | fireye_D1 |
| 5 | 00101 | dhrystone | 15 | 01111 | fireye_I2 |
| 6 | 00110 | quick_sort | 16 | 10000 | inner_product |
| 7 | 00111 | select_sort | 17 | 10001 | lookup_table |
| 8 | 01000 | sha | 18 | 10010 | loop_induction |
| 9 | 01001 | stream_copy | 19 | 10011 | my_memcmp |
| 10 | 01010 | stringsearch | 20 | 10100 | minmax_sequence |

## 核对和排查

- 如果有多根 JTAG 线，在 `both`、`ours` 或 `openla500` 后加一个空格和目标路径最后一段序列号。GUI 中也可以把序列号作为最后一个参数传入。目标不唯一时脚本停止。
- DDR 校验失败时脚本不会主动释放处理器复位。检查供电、板型、JTAG 连线和配套文件，重新配置后再测。自动测试遇到自检失败、单项等待超过 60 秒或显示异常会停止，保留已通过的行。
- 两版均用官方 create_project.tcl 建立完整 SoC 工程，只调整 CPU 时钟。保留原始 XDC、综合和实现策略，开启 RUN_PERF_TEST，关闭 RUN_FUNC_TEST 和 RUN_PERF_NO_DELAY。板上使用 DDR3，按官方逻辑对读、写响应延迟展宽 5 倍。上板与仿真的程序循环次数、内存和 CPU 时钟均有差异。
- timing.csv 记录 PLL 频率、布线后时序和 bit、ltx 的 SHA-256。reports 目录含两份实现的时钟、布线、时序、总线偏斜、资源与 DRC 报告。原约束仍有配置电压、时钟缓冲和 BRAM 异步控制等警告。交付前已核对实现报告并离线测试 Tcl，实板运行结果以本机生成的 CSV 为准。
