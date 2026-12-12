# 车站售票管理系统 — 数据库脚本说明

> 对应《数据库原理实践》课程设计。18 张基本表、10 个显式索引、24 个视图、5 个触发器、3 个函数、33 个存储过程。

## 一、执行顺序（务必按序，每步看是否报错）

首次在本机建库可直接运行项目根目录的 `init-db.cmd`，由程序依次执行下表脚本。已使用本版脚本建库的电脑请直接运行 `start.cmd`。脚本 07 会清空业务数据，请勿在已有库上重跑。

如需手工初始化新库，可在 SSMS 中按表中顺序执行。每执行完一个文件确认没有报错再继续。

| 顺序 | 文件 | 内容 | 对应报告章节 |
|---|---|---|---|
| 1 | `01_schema.sql` | 18 张基本表、约束、角色编码唯一索引和 3 个字典视图 | 5.2 / 5.4 |
| 2 | `02_indexes_views.sql` | 9 个索引和 6 个业务视图 | 4.3 / 5.3 |
| 3 | `03_triggers.sql` | 2 个序列 + 5 个触发器 | 5.3 |
| 4 | `04_functions_queries.sql` | 3 个函数和 6 个存储过程 | 5.3 |
| 5 | `05_transactions.sql` | 11 个事务型存储过程 | 5.3 |
| 6 | `06_permissions.sql` | 4 个角色 + 3 个测试用户 + GRANT/DENY | 4.3 / 5.3 |
| 7 | `07_seed.sql` | 清空业务表并加载演示数据 | 7.1 |
| 8 | `08_application.sql` | 登录、订单、调度、管理和报表接口 | 6.3 |

## 二、环境要求

- 推荐 Microsoft SQL Server **2022 或更新版本**，数据库兼容级别至少 130。
- 手工执行脚本时可使用 SSMS 19 或更高版本。浏览器访问售票系统无需安装 SSMS。
- 执行身份需有 `CREATE DATABASE` 权限（用 Windows 身份验证登录本机实例即可）

## 三、预期数据量（`07_seed.sql` 末尾会自动打印）

| 表 | 行数 | 表 | 行数 |
|---|---|---|---|
| station | 52 | service | 100 |
| line | 50 | service_seat | ≈5000 |
| line_station | 300 | segment_occupancy | 500 |
| vehicle | 60 | passenger | 300 |
| sys_user | 50 | ticket_order | 400 |
| fare_rule | 60 | ticket | 800 |
| service_notice | 60 | payment | 360 |
| oplog | 300 | refund | 80 |
| checkin | 160 | business_code | 51 |

业务字典的候选键为（类别，编号）和（类别，名称）。类别由引用表的计算列确定，复合外键把各字段限定在对应类别中。`seat_type`、`ticket_type`、`sys_role` 是字典视图，分别提供 6 种席别、4 个票种和 4 个角色。座位偏好和支付方式由 `vw_BookingOptions` 提供。

车票以 `ticket_id` 和 `ticket_no` 为候选键。班次内的座位由（班次，座位号）唯一标识，席别从该座位取得。乘车站点由班次对应线路和上下车站序取得。票面保留成交价，检票时间从唯一的检票记录读取。车辆定员由车辆表提供。

查询与分座都调用 `fn_AvailableSeats`。若两座车的 1A 在第一段有人、1B 在第二段有人，两段峰值占用为 1，全程可用座位为 0。相邻区段仍可复用同一座位。

### 运行时接口

- `sp_FillDemoServices` 复用初始化排班规则，启动与每日零点为未来五天补班。`sp_RefreshServices` 在启动和每 30 秒更新始发状态并清理过期订单。
- `vw_ServiceStops.stop_at` 为始发时刻加本站分钟偏移。`sp_QueryTimetable` 的日期参数为上车日，返回 `board_at` 和 `arrive_at`。退改签和支付截止时间同样以本站为准。
- `sp_RefundGroupOrder` 接收团体订单 ID、操作员 ID 和退票原因，返回退票张数、手续费与实退金额，任一成员不可退时整单回滚。
- `vw_ClerkDailySales` 按成功支付流水与实退流水统计。改签流水只记带符号的差额。`vw_LineRevenue` 汇总有效票款及手续费。`vw_ServiceLoadFactor` 使用已售和已检票人数最多的区段计算峰值上座率。

## 四、答辩演示脚本（按顺序粘贴执行，效果最直观）

### 场景 1：区间售票与席位复用

```sql
USE StationTicketingDB;
-- 找一个 6 站的班次，看它的区段占用
DECLARE @svc INT = (SELECT MIN(service_id) FROM dbo.vw_ServiceStops
                    WHERE status=N'待发车' AND seq_no=1 AND stop_at>SYSDATETIME());
EXEC dbo.sp_ShowSegmentOccupancy @service_id = @svc;

-- 同一座位先卖 1→3，再卖 3→6，两段不重叠 → 都成功，且落在同一座位
DECLARE @o BIGINT, @on VARCHAR(32), @t BIGINT, @tn VARCHAR(32),
        @f DECIMAL(8,2), @sn VARCHAR(10);
EXEC dbo.sp_CreateOrder @channel=N'窗口', @user_id=2, @order_id=@o OUTPUT, @order_no=@on OUTPUT;
EXEC dbo.sp_AddTicket @order_id=@o, @service_id=@svc, @from_seq=1, @to_seq=3,
     @passenger_id=1, @ticket_type_id=1, @ticket_id=@t OUTPUT, @ticket_no=@tn OUTPUT,
     @fare=@f OUTPUT, @seat_no=@sn OUTPUT;
SELECT @sn AS 第一张票座位号, @f AS 票价;

EXEC dbo.sp_AddTicket @order_id=@o, @service_id=@svc, @from_seq=3, @to_seq=6,
     @passenger_id=2, @ticket_type_id=1, @ticket_id=@t OUTPUT, @ticket_no=@tn OUTPUT,
     @fare=@f OUTPUT, @seat_no=@sn OUTPUT;
SELECT @sn AS 第二张票座位号;      -- 应与第一张相同，即"席位复用"

-- 再看区段占用：1→2、2→3 各 +1，3→4、4→5、5→6 也各 +1
EXEC dbo.sp_ShowSegmentOccupancy @service_id = @svc;
```

### 场景 2：区间冲突被拒绝

```sql
-- 对同一座位再卖 2→4（与 1→3 重叠）→ 应自动跳到别的座位或报"已无可用座位"
```

### 场景 3：退票费率

```sql
-- 本站上车前至少 2 小时收 10%，不足 2 小时收 20%，到点后拒绝办理
DECLARE @ticket bigint = (SELECT MIN(ticket_id) FROM dbo.vw_TicketDetail
                          WHERE status=N'已售' AND board_at>SYSDATETIME());
DECLARE @r DECIMAL(4,2), @fee DECIMAL(8,2), @amt DECIMAL(8,2);
EXEC dbo.sp_RefundTicket @ticket_id = @ticket, @operator_id = 2,
     @refund_rate=@r OUTPUT, @refund_fee=@fee OUTPUT, @refund_amount=@amt OUTPUT;
SELECT @r AS 费率, @fee AS 手续费, @amt AS 实退;
```

### 场景 4：权限隔离

```sql
EXECUTE AS USER = N'u_clerk';
    SELECT TOP 5 * FROM dbo.vw_TicketDetail;   -- 成功
    SELECT TOP 5 * FROM dbo.ticket;            -- 报错：拒绝 SELECT 权限
REVERT;
```

### 场景 5：超时订单精准失效

```sql
-- 把某待支付订单的失效时间改到 1 分钟前
UPDATE dbo.ticket_order SET expire_at = DATEADD(MINUTE,-1,SYSDATETIME())
 WHERE order_id = (SELECT MIN(order_id) FROM dbo.ticket_order WHERE pay_status = N'待支付');

DECLARE @n INT;
EXEC dbo.sp_ReleaseExpiredOrders @released = @n OUTPUT;
SELECT @n AS 本次释放订单数;
```

### 场景 6：一致性对账

```sql
EXEC dbo.sp_CheckConsistency;   -- 无结果集 = 预计算表与车票事实完全吻合
```

## 五、常见报错处理

| 报错 | 原因 | 处理 |
|---|---|---|
| `对象名 'seq_ticket_no' 无效` | 跳过了 03 文件 | 按顺序重跑 |
| `拒绝了对对象 'ticket' 的 SELECT 权限` | 权限已生效 | 正常现象，演示时正好用 |
| `违反外键约束 FK_ticket_status` | 车票状态未在业务字典中定义 | 核对 `ticket_status` 类别 |
| `座位区间冲突` | 直接 INSERT 了重叠区间 | 正常，说明触发器在起作用 |
| `06` 报"用户已存在" | 重复执行 | 已加判断，可忽略或无影响 |
| `07` 重复执行后数据翻倍 | 上次中断未清空 | 重新完整执行 07（开头会清空） |
