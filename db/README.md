# 车站售票管理系统 — 数据库脚本说明

> 对应《数据库原理实践》课程设计。18 张基本表、11 个显式索引、26 个视图、5 个触发器、4 个函数、38 个存储过程。

[开发交接](../HANDOFF.md) · [字段、键与外键](字段目录.md) · [只读核验](../tools/verify_handoff.sql)

## 一、执行顺序

首次在本机建库可直接运行项目根目录的 `init-db.cmd`，由程序依次执行下表脚本。已使用本版脚本建库的电脑请直接运行 `start.cmd`。脚本 07 会清空业务数据，请勿在已有库上重跑。

上一个版本的数据库可通过项目根目录的 `.\start.cmd --upgrade-db` 升级，04、05、06、08 及铁路数据准备、滚动补班在同一个事务中执行。旧版通过 GATE 闸口识别的售票员在首次升级时迁移到检票员角色。

如需手工初始化新库，可在 SSMS 中按表中顺序执行。每执行完一个文件确认没有报错再继续。

| 顺序 | 文件 | 内容 | 对应报告章节 |
|---|---|---|---|
| 1 | `01_schema.sql` | 18 张基本表、约束、角色编码唯一索引和 3 个字典视图 | 5.2 / 5.4 |
| 2 | `02_indexes_views.sql` | 9 个索引和 6 个业务视图 | 4.3 / 5.3 |
| 3 | `03_triggers.sql` | 2 个序列 + 5 个触发器 | 5.3 |
| 4 | `04_functions_queries.sql` | 4 个函数和 7 个存储过程 | 5.3 |
| 5 | `05_transactions.sql` | 改签自引用外键、筛选唯一索引及 11 个事务型存储过程 | 5.3 |
| 6 | `06_permissions.sql` | 5 个业务角色、7 个无登录用户及基础接口授权 | 4.3 / 5.3 |
| 7 | `07_seed.sql` | 清空业务表并加载演示数据 | 7.1 |
| 8 | `08_application.sql` | 登录、订单、调度、管理和报表接口及授权 | 6.3 |

## 二、环境要求

- 推荐 Microsoft SQL Server **2022 或更新版本**，数据库兼容级别至少 130。
- 手工执行脚本时可使用 SSMS 19 或更高版本。浏览器访问售票系统无需安装 SSMS。
- 新建库需要建库和配置库内对象、用户与角色的权限。日常使用 Windows 身份验证，运行账号需能切换到应用使用的无登录数据库用户。

## 三、预期数据量（`07_seed.sql` 末尾会自动打印）

| 表 | 行数 | 表 | 行数 |
|---|---|---|---|
| station | 72 | service | 130 |
| line | 50 | service_seat | 6,620 |
| line_station | 300 | segment_occupancy | 650 |
| vehicle | 60 | passenger | 300 |
| sys_user | 50 | ticket_order | 520 |
| fare_rule | 60 | ticket | 1,040 |
| service_notice | 60 | payment | 468 |
| oplog | 300 | refund | 104 |
| checkin | 208 | business_code | 53 |

上表为新建库实测值。52 个公路站和 20 个铁路站分别服务两类线路。公路 10 条线 × 5 天 × 2 班共有 4,820 个普通座。铁路 5 条线 × 3 天 × 2 班共有 1,200 个硬座、600 个硬卧。两个席别共用同一批 30 个班次。每班生成 4 单 8 票，每单分两段，铁路订单交替选择硬座和硬卧。

升级不会执行 07。仅迁移尚无班次、站序与名称符合原始样本的 TL 线路。旧库原有的票价规则保留，调价界面隐藏与运输方式不匹配的旧规则。演示铁路规则覆盖第 1 至 6、2 至 5、1 至 5 站，其他区间按公式计算。补班和交易后用 [只读核验](../tools/verify_handoff.sql) 查看实际规模。

业务字典的候选键为（类别，编号）和（类别，名称）。类别由引用表的计算列确定，复合外键把各字段限定在对应类别中。`seat_type`、`ticket_type`、`sys_role` 是字典视图，分别提供 6 种席别、4 个票种和 5 个角色。座位偏好和支付方式由 `vw_BookingOptions` 提供。

车票以 `ticket_id` 和 `ticket_no` 为候选键。班次内的座位由（班次，座位号）唯一标识，席别从该座位取得。乘车站点由班次对应线路和上下车站序取得。票面保留成交价，检票时间从唯一的检票记录读取。车辆定员由车辆表提供。

查询与分座都调用 `fn_AvailableSeats`。若两座车的 1A 在第一段有人、1B 在第二段有人，两段峰值占用为 1，全程可用座位为 0。相邻区段仍可复用同一座位。

新票的 `ticket.original_ticket_id` 引用原车票，筛选唯一索引保证一张原票最多关联一张新票。`sp_ChangeTicket` 锁定原票，拒绝已改签原票和改签产生的新票。新版通过外键双向查询，旧版已存在的改签支付流水也会触发二次改签限制。升级不根据旧日志推测车票关系。

### 运行时接口

- `sp_FillDemoServices` 复用初始化排班规则，启动与每日零点为公路未来五天、铁路未来三天补班。`sp_RefreshServices` 在启动和每 30 秒更新始发状态并清理过期订单。
- `vw_ServiceStops.stop_at` 为始发时刻加本站分钟偏移。`sp_QueryTimetable` 的日期参数为上车日，可选第四参数为运输方式。按班次与席别返回上下车时刻、席别编号、席别名、成人价、该席别总数及余票。退改签和支付截止时间同样以本站为准。
- `sp_RefundGroupOrder` 接收团体订单 ID、操作员 ID 和退票原因，返回退票张数、手续费与实退金额，任一成员不可退时整单回滚。
- `vw_ClerkDailySales` 按成功支付流水与实退流水统计。改签流水只记带符号的差额。`vw_LineRevenue` 汇总有效票款及手续费。`vw_ServiceLoadFactor` 使用已售和已检票人数最多的区段计算峰值上座率。
- `sp_PlanService` 将混排选项 0 转成硬座 2 和混排标记，`sp_GenServiceSeats` 把最后三分之一（向下取整）生成为硬卧 4。公路只能使用普通座 1。
- `sp_QueryAvailableSeats`、`sp_SellTicket`、`sp_AddTicket`、`sp_BookForSession`、`sp_GroupBooking`、`sp_ChangeTicket` 在末尾增加可选的 `@seat_type_id`。座位列表可不筛选，混排售票必须指定。错误 50117 表示编排不合法，50118 表示未选席别，50035 表示该区间所选席别无余票。
- `sp_ChangeOptions` 接收当前售后页的车票编号 JSON 数组，按相同线路、上下车站序和原票种提供候选班次、席别、余票与报价。网页过滤原班次，提交时由改签过程复核。

### 接口定位

下表列出应用入口和内部调用。过程之间按同一事务组合，网页角色只获得对应入口的权限。修改前先检查过程定义和 [授权脚本](06_permissions.sql)，应用接口的补充授权在 [08 末尾](08_application.sql)。

| 用途 | 存储过程 | 查询视图 |
|---|---|---|
| 登录与员工会话 | `sp_LoginStaff`、`sp_CurrentStaff`、`sp_IdentifyPassenger` | `sys_role` |
| 选择站点、票种和座位 | `sp_QueryTimetable`、`sp_QueryAvailableSeats`、`sp_ShowSegmentOccupancy` | `vw_BookingStations`、`vw_BookingOptions`、`vw_BookingTypes`、`seat_type`、`ticket_type` |
| 网站与窗口下单 | `sp_FindPassenger`、`sp_BookForSession`、`sp_GroupBooking` | `vw_ServiceStops` |
| 内部建单与锁座 | `sp_SellTicket`、`sp_CreateOrder`、`sp_AddTicket` | `vw_TicketDetail` 是明细查询底层视图 |
| 订单、支付与超时 | `sp_OpenTicket`、`sp_OrderHistory`、`sp_PayForSession`、`sp_PayOrder`、`sp_ReleaseExpiredOrders` | `vw_MyTickets` |
| 退改签与检票 | `sp_RefundTicket`、`sp_RefundGroupOrder`、`sp_ChangeTicket`、`sp_CheckIn` | `vw_AfterSales`、`vw_ActualBoarding` |
| 调度、定价 | `sp_PlanService`、`sp_Reschedule`、`sp_AdjustFare`、`sp_StopService` | `vw_ServiceTimetable`、`vw_ScheduleOptions`、`vw_FareRules` |
| 班次生成与后台维护 | `sp_CreateService`、`sp_GenServiceSeats`、`sp_FillDemoServices`、`sp_RefreshServices` | 由启动任务和排班过程调用 |
| 基础资料 | `sp_EditStation`、`sp_EditLine`、`sp_EditLineStop`、`sp_EditVehicle`、`sp_EditSeatType` | `vw_AdminStation`、`vw_AdminLine`、`vw_AdminLineStop`、`vw_AdminVehicle`、`vw_AdminSeatType` |
| 员工及日志 | `sp_EditStaff` | `vw_AdminStaff`、`vw_StationRoles`、`vw_OperationLog` |
| 库存对账及经营报表 | `sp_CheckConsistency` 供维护人员核对区段占用 | `vw_ClerkDailySales`、`vw_ServiceLoadFactor`、`vw_RefundSummary`、`vw_LineRevenue` |

**核对票价与库存**　[04](04_functions_queries.sql) 中的 `fn_CalcFare` 按上车日匹配区间定价，有匹配规则时应用票种折扣，否则用里程差、线路费率、席别系数和折扣计算。按席别查余票用 `fn_ClassAvailability`，整班用 `fn_GetAvailability`，核对具体座位用 `fn_AvailableSeats`。排查占用冲突时，先看 `IX_ticket_seat_range` 覆盖的班次、座位、起止站序和票状态。

**排查写入异常**　[03](03_triggers.sql) 中的 `trg_ticket_Occupy_Insert`、`trg_ticket_Occupy_Update`、`trg_ticket_Occupy_Delete` 按车票变更维护区段计数。另两个触发器 `trg_ticket_CheckOverlap` 和 `trg_ticket_NoRefundAfterCheckin` 负责拒绝座位冲突和已检票后退票。不要手工修改计数掩盖差异。

## 四、日常核验与演示

使用有查看权限的维护账号，在 SSMS 中选中 `StationTicketingDB` 执行以下查询。日常核验也可以在项目根目录一次执行 [只读脚本](../tools/verify_handoff.sql)。

```powershell
sqlcmd -S lpc:. -E -C -b -f 65001 -i tools\verify_handoff.sql
```

脚本检查对象数量、各表行数、角色成员、未来班次、线路时距、区段缺口、座位冲突和累计收支。它不执行补班、释放订单或写入业务表。对账过程在当前会话中使用临时表。营业中数据可能变化，比较不同查询的金额时应选交易平稳时段。

### 1. 找出相邻区间复用同一座位的票

```sql
SELECT TOP (5) a.service_id, a.seat_no, a.ticket_no AS first_ticket,
       b.ticket_no AS next_ticket, a.from_seq, a.to_seq AS transfer_seq, b.to_seq
FROM dbo.ticket a JOIN dbo.ticket b
  ON b.service_id=a.service_id AND b.seat_no=a.seat_no AND b.from_seq=a.to_seq
WHERE a.status IN (N'已售',N'已检票') AND b.status IN (N'已售',N'已检票')
ORDER BY a.ticket_id;
```

第一位乘客的下车站序等于第二位的上车站序。无结果只说明当前数据没有这类样本。

### 2. 区分占用峰值与可售余票

```sql
DECLARE @svc int = (
    SELECT TOP (1) service_id FROM dbo.vw_ServiceStops
    WHERE seq_no=1 AND line_id=1 AND status=N'待发车' AND stop_at>SYSDATETIME()
    ORDER BY stop_at
);
IF @svc IS NOT NULL
BEGIN
    EXEC dbo.sp_ShowSegmentOccupancy @service_id=@svc;
    SELECT total_seats, max_occupied, remaining
    FROM dbo.fn_GetAvailability(@svc,1,6);
    SELECT COUNT(*) AS available_seats FROM dbo.fn_AvailableSeats(@svc,1,6);
END;
```

以六站演示线路为例，`remaining` 和 `available_seats` 应一致。要检查真正的区间冲突，看只读脚本的 `overlapping_pairs`，预期为 0。

### 3. 只读核对退款

```sql
SELECT TOP (5) t.ticket_no, t.fare, r.refund_rate, r.refund_fee,
       r.refund_amount, t.fare-r.refund_fee-r.refund_amount AS difference
FROM dbo.refund r JOIN dbo.ticket t ON t.ticket_id=r.ticket_id
ORDER BY r.refund_id DESC;
```

每张已退款车票的 `difference` 应为 0。退票手续费按票取整后汇总。检验写入流程请使用下方的事务回滚测试。

### 4. 对比售票员与检票员权限

```sql
EXECUTE AS USER=N'u_clerk';
SELECT USER_NAME() AS principal_name,
       HAS_PERMS_BY_NAME('dbo.ticket','OBJECT','SELECT') AS raw_ticket,
       HAS_PERMS_BY_NAME('dbo.vw_AfterSales','OBJECT','SELECT') AS after_sales,
       HAS_PERMS_BY_NAME('dbo.sp_ChangeTicket','OBJECT','EXECUTE') AS change_ticket;
REVERT;

EXECUTE AS USER=N'u_gate';
SELECT USER_NAME() AS principal_name,
       HAS_PERMS_BY_NAME('dbo.sp_CheckIn','OBJECT','EXECUTE') AS check_in,
       HAS_PERMS_BY_NAME('dbo.sp_ChangeTicket','OBJECT','EXECUTE') AS change_ticket;
REVERT;
```

只允许的操作应返回 1。没有权限或对象对当前用户不可见时，可能返回 0 或 NULL。完整执行每组语句以恢复身份。应用中的个人订单还要求连接带有已验证的身份编号。

### 5. 查看超时或错过乘车时间的锁座

```sql
SELECT DISTINCT o.order_no, o.expire_at, b.stop_at
FROM dbo.ticket_order o
JOIN dbo.ticket t ON t.order_id=o.order_id
JOIN dbo.vw_ServiceStops b ON b.service_id=t.service_id AND b.seq_no=t.from_seq
WHERE o.pay_status=N'待支付' AND t.status=N'已锁定'
  AND (o.expire_at<=SYSDATETIME() OR b.stop_at<=SYSDATETIME());
```

正常运行时，下一轮刷新后过期锁座应被释放。若同一订单持续出现，检查主机服务和定时任务日志，无需手动改写失效时间。

### 6. 检查区段占用

```sql
EXEC dbo.sp_CheckConsistency;
```

差异结果集应为零行。该过程按已有区段逐项比较，缺少整条区段记录时需另看只读脚本的 `missing_segments`。同时确认 `invalid_routes`、`invalid_load` 均为 0，`signed_paid - refunded`、`net_cash`、`line_net` 三项相等。

### 需要验证写入时

在有演示数据的测试库中执行 `.\.venv\Scripts\python.exe -B tests\verify_sql.py -v`。脚本需要 TL01 有两个次日起可售的混排班次，且 1 号线路至少两个距离始发超过 3 小时、1 至 3 站区间余票至少两张的班次，并使用种子员工与乘客。测试会临时修改费率、售票和退改签，事务结束后回滚，编号可能跳号。

## 五、常见报错处理

| 报错 | 原因 | 处理 |
|---|---|---|
| `对象名 'seq_ticket_no' 无效` | 03 序列未创建或连错实例 | 先核对实例和已执行批次，切勿在已有库重跑全套脚本 |
| `拒绝了对对象 'ticket' 的 SELECT 权限` | 权限已生效 | 正常现象，演示时正好用 |
| `违反外键约束 FK_ticket_status` | 车票状态未在业务字典中定义 | 核对 `ticket_status` 类别 |
| `座位区间冲突` | 直接 INSERT 了重叠区间 | 正常，说明触发器在起作用 |
| `06` 报"用户已存在" | 重复执行 | 先核对已有用户类型及其角色，确认授权成功后再使用 |
| 升级后提示缺少接口 | 脚本版本不一致 | 检查升级报错和数据库实例，切勿重跑 07 |
