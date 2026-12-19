# Canal design review

Open [Capture](prototype/index.html) locally. No server, adapter, or package
installation is required. The fixture and its signal definitions are synthetic.

1. **Cycle gap** returns to the first MotorStatus sample after the interruption.
   Compare the two cursors, the blank section of the speed plot, and the cycle column.
2. Click **Only this ID**, step left, and press **Set A**. Step right to compare
   decoded speed. Click **Clear** to see interleaved traffic again.
3. Press **/** and type BatteryState. Zoom with **+**, click the plot to seek,
   then use **Replay**. **Export filtered JSON** downloads matching frames
   across the full capture, including the filter and cursor times.
4. [Trace](prototype/trace.html), [Signals](prototype/signals.html) and
   [Adapters](prototype/adapters.html) are independent legacy demos.

## 中文走查

直接打开 [Capture](prototype/index.html)，使用内置合成报文，无需硬件或服务器。

1. 点 **Cycle gap** 回到转速报文恢复的第一帧。对照 A/B 游标、转速曲线缺口和报文周期。
2. 点 **Only this ID**，按左方向键回到上一帧，点 **Set A**，再按右方向键比较转速。点 **Clear** 恢复其他报文。
3. 按 **/** 输入 BatteryState，点 **+** 放大，点击波形定位，再点 **Replay** 回放。**Export filtered JSON** 导出整个记录中匹配的帧、筛选条件及游标时间。
4. Trace、Signals 和 Adapters 保留独立演示状态。
