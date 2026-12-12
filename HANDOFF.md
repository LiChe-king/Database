# 项目交接文档（HANDOFF）

> 以下内容记录早期开发安排。当前单机部署和局域网访问请按 [README](README.md) 操作。已有售票库请直接运行 `start.cmd`，不要重复加载演示数据。

> 项目：《数据库原理实践》课程设计 — **车站售票管理系统**
> 本文档面向接手开发的同学。目标是：**不需要问原作者，照此文从零跑通并继续开发。**
> 预计上手时间：环境 0.5 天 + 跑通数据库 0.5 天。

---

## 一、这个项目现在是什么状态

### 已完成（可直接使用，不要重写）

| 交付物 | 位置 | 状态 |
|---|---|---|
| 数据库设计（20 张表 + 主外键 + CHECK 约束） | `db/01_schema.sql` | 完成 |
| 索引（10 个）与视图（5 个） | `db/02_indexes_views.sql` | 完成 |
| 序列（2 个）与触发器（5 个） | `db/03_triggers.sql` | 完成 |
| 函数（2 个）与查询类存储过程（5 个） | `db/04_functions_queries.sql` | 完成 |
| 事务型存储过程（10 个） | `db/05_transactions.sql` | 完成 |
| 角色与权限（4 角色 + GRANT/DENY） | `db/06_permissions.sql` | 完成 |
| 测试数据（可重复执行） | `db/07_seed.sql` | 完成 |
| 答辩演示脚本 | `db/README.md` | 完成 |
| 参考文献（已核对卷期页码） | `docs/参考文献.md` | 完成 |
| 报告九章骨架（含图表清单、字数分配） | `docs/报告骨架.md` | 完成 |

### 未完成（需要你来做）

| 任务 | 说明 | 优先级 |
|---|---|---|
| Flask 应用 | 见第六节任务清单 | **P0** |
| 界面截图 18 张 | 做完应用才有 | P0 |
| Visio 图 9 张 | 功能模块图、数据流图、E-R 图 | P0 |
| 报告正文 | 骨架已给，按【待填】补 | P0 |
| 20 张表的字段说明三线表 | 可从 `01_schema.sql` 逐表抄 | P1 |
| 性能测试 | 选做加分项 | P2 |

### 重要前提

**数据库脚本尚未在真实 SQL Server 上执行过**（原作者机器上没有实例）。所以你的第一件事不是写代码，而是**把 7 个脚本跑通**。若有报错，先按 `db/README.md` 第五节的对照表排查。

---

## 二、目录结构

```
D:\sqlexp\
├─ HANDOFF.md              ← 本文件
├─ db\
│  ├─ README.md            执行顺序 + 答辩演示脚本 + 报错对照
│  ├─ 01_schema.sql        建库建表
│  ├─ 02_indexes_views.sql 索引与视图
│  ├─ 03_triggers.sql      序列与触发器
│  ├─ 04_functions_queries.sql
│  ├─ 05_transactions.sql
│  ├─ 06_permissions.sql
│  └─ 07_seed.sql          测试数据
├─ docs\
│  ├─ 参考文献.md
│  └─ 报告骨架.md
└─ app\                    ← 你要新建的 Flask 应用
```

---

## 三、第一步：环境搭建（约 2 小时）

### 3.1 安装 SQL Server

1. 下载 **SQL Server 2022 Express**（免费）：
   `https://www.microsoft.com/zh-cn/sql-server/sql-server-downloads` → 选 Express → 基本安装
2. 安装时记住**实例名**，默认是 `SQLEXPRESS`，完整写法 `localhost\SQLEXPRESS`
3. 安装 **SSMS**（SQL Server Management Studio）：
   `https://learn.microsoft.com/zh-cn/sql/ssms/download-sql-server-management-studio-ssms`
4. 用 **Windows 身份验证** 连接 `localhost\SQLEXPRESS`

### 3.2 安装 ODBC 驱动（Python 连库必需）

下载 **ODBC Driver 18 for SQL Server**：
`https://learn.microsoft.com/zh-cn/sql/connect/odbc/download-odbc-driver-for-sql-server`

装完后在命令行验证（应列出 `ODBC Driver 18 for SQL Server`）：

```bash
python -c "import pyodbc; print(pyodbc.drivers())"
```

### 3.3 安装 Python 依赖

```bash
pip install flask pyodbc apscheduler
```

---

## 四、第二步：把数据库跑起来（约 1 小时）

### 4.1 按顺序执行 7 个脚本

在 SSMS 中依次打开、执行，**每个文件确认消息窗口无红色报错再执行下一个**：

```
01_schema.sql → 02_indexes_views.sql → 03_triggers.sql →
04_functions_queries.sql → 05_transactions.sql →
06_permissions.sql → 07_seed.sql
```

### 4.2 跑通后的验证点（逐条核对，全过才算成功）

| # | 验证内容 | 执行 | 预期 |
|---|---|---|---|
| 1 | 表数量 | `SELECT COUNT(*) FROM sys.tables` | 20 |
| 2 | 数据量 | `07_seed.sql` 末尾自动打印 | ticket=800、service=100、station=52 |
| 3 | 一致性对账 | `EXEC dbo.sp_CheckConsistency` | 打印"一致性校验通过"，无结果集 |
| 4 | 区间余票 | `SELECT * FROM dbo.fn_GetAvailability(1,1,3)` | remaining 为 0~45 之间的数 |
| 5 | 时刻表查询 | `EXEC dbo.sp_QueryTimetable 1,3,'2026-12-05'` | 返回若干班次与余票 |
| 6 | 区段占用 | `EXEC dbo.sp_ShowSegmentOccupancy 1` | 返回 5 行（6 站 → 5 个区段） |
| 7 | 权限生效 | 见 `db/README.md` 场景 4 | 查基表报"拒绝 SELECT 权限" |

### 4.3 如果报错

先看 `db/README.md` 第五节的对照表。仍无法解决，把**完整报错信息 + 出错的文件名 + 出错的行号**发出来，不要只发"报错了"。

---

## 五、数据库接口契约（**最重要的一节，请勿自行改 SQL**）

### 5.1 铁律

> **应用层禁止写裸 SQL 做增删改。所有写操作必须调用存储过程，查询走视图或存储过程。**

原因：区间重叠判断、座位分配、退票费率、并发加锁全部在存储过程里实现。绕过它自己写 `INSERT INTO ticket`，会出现超售和数据不一致，且触发器会直接报错。

### 5.2 连接串

```python
CONN_STR = (
    "DRIVER={ODBC Driver 18 for SQL Server};"
    "SERVER=localhost\\SQLEXPRESS;"
    "DATABASE=StationTicketingDB;"
    "Trusted_Connection=yes;"
    "TrustServerCertificate=yes;"      # 驱动 18 默认强制加密，本地不加这句会连不上
)
```

### 5.3 调用方式（OUTPUT 参数的正确写法）

pyodbc 直接绑定 OUTPUT 参数很麻烦，**用 T-SQL 的 DECLARE 包一层**，一次取回所有输出：

```python
import pyodbc

SQL_SELL = """
DECLARE @oid BIGINT, @ono VARCHAR(32), @tid BIGINT, @tno VARCHAR(32),
        @fare DECIMAL(8,2), @seat VARCHAR(10);
EXEC dbo.sp_SellTicket
     @service_id = ?, @from_seq = ?, @to_seq = ?, @passenger_id = ?,
     @ticket_type_id = ?, @channel = ?, @user_id = ?, @prefer = ?,
     @free_child_count = ?,
     @order_id = @oid OUTPUT, @order_no = @ono OUTPUT,
     @ticket_id = @tid OUTPUT, @ticket_no = @tno OUTPUT,
     @fare = @fare OUTPUT, @seat_no = @seat OUTPUT;
SELECT @oid AS order_id, @ono AS order_no, @tid AS ticket_id,
       @tno AS ticket_no, @fare AS fare, @seat AS seat_no;
"""

with pyodbc.connect(CONN_STR) as conn:
    cur = conn.cursor()
    row = cur.execute(SQL_SELL, (svc_id, 1, 3, 1, 1, '窗口', 2, '无', 0)).fetchone()
    order_id, order_no, ticket_id, ticket_no, fare, seat_no = row
```

### 5.4 存储过程清单

| # | 过程 | 参数（IN） | 输出（OUTPUT） | 用途 |
|---|---|---|---|---|
| 1 | `sp_QueryTimetable` | from_station_id, to_station_id, depart_date | 结果集 | 乘客查班次与余票 |
| 2 | `sp_QueryAvailableSeats` | service_id, from_seq, to_seq, prefer | 结果集 | 查某区间可用座位 |
| 3 | `sp_ShowSegmentOccupancy` | service_id | 结果集 | 查区段占用（调试/演示） |
| 4 | `sp_CreateService` | line_id, vehicle_id, depart_date, depart_time, seat_type_id | service_id | 建班次（自动生成座位） |
| 5 | `sp_GenServiceSeats` | service_id, seat_type_id | — | 补生成座位（一般不用直接调） |
| 6 | `sp_CreateOrder` | channel, user_id, order_type, expire_minute | order_id, order_no | 建单 |
| 7 | `sp_AddTicket` | order_id, service_id, from_seq, to_seq, passenger_id, ticket_type_id, prefer, free_child_count | ticket_id, ticket_no, fare, seat_no | 往订单加一张票 |
| 8 | `sp_SellTicket` | 同 7 的入参 + channel, user_id | order_id, order_no, ticket_id, ticket_no, fare, seat_no | 窗口一键售票 |
| 9 | `sp_PayOrder` | order_id, pay_method | pay_amount | 模拟支付 |
| 10 | `sp_ReleaseExpiredOrders` | — | released（释放条数） | 超时订单回收 |
| 11 | `sp_RefundTicket` | ticket_id, operator_id, reason | refund_rate, refund_fee, refund_amount | 退票 |
| 12 | `sp_ChangeTicket` | ticket_id, new_service_id, operator_id, prefer | new_ticket_id, new_ticket_no, new_seat_no, diff_amount | 改签 |
| 13 | `sp_CheckIn` | ticket_no, gate_no, operator_id | — | 检票 |
| 14 | `sp_StopService` | service_id, reason, operator_id | refund_cnt | 停班 + 全额退款 |
| 15 | `sp_CheckConsistency` | — | 结果集 | 数据对账 |

### 5.5 函数

| 函数 | 调用方式 | 返回 |
|---|---|---|
| `fn_GetAvailability(service_id, from_seq, to_seq)` | 表值函数，`SELECT * FROM dbo.fn_GetAvailability(1,1,3)` | service_id, total_seats, max_occupied, remaining |
| `fn_CalcFare(line_id, from_seq, to_seq, seat_type_id, ticket_type_id, travel_date)` | 标量，`SELECT dbo.fn_CalcFare(1,1,6,1,1,'2026-12-05')` | 票价 DECIMAL(8,2) |

### 5.6 错误码对照（THROW 抛出的错误号，应用层据此给友好提示）

捕获方式：`except pyodbc.Error as e`，从 `e.args` 里取错误号。

| 错误号 | 含义 | 建议提示 |
|---|---|---|
| 50021 | 售票渠道非法 | 系统错误 |
| 50031 | 班次不存在 | 班次已下架 |
| 50032 | 班次已停售/发车/取消 | 该班次已停止售票 |
| 50033 | 订单不存在或非待支付 | 订单已失效，请重新下单 |
| 50034 | 上下车站序非法 | 请选择正确的上下车站 |
| 50035 | 该区间已无可用座位 | **余票不足，请换乘其他班次** |
| 50041 | 订单不存在 | 系统错误 |
| 50042 | 订单状态非待支付 | 订单已处理，请勿重复支付 |
| 50043 | 订单已超时 | 订单已超时，请重新下单 |
| 50051 | 车票不存在 | 车票不存在 |
| 50052 | 已检票不能退票 | 已检票，无法退票 |
| 50053 | 只有已售车票能退 | 该票状态不支持退票 |
| 50054 | 班车已发车不予退票 | 班车已发车，不予退票 |
| 50061 | 车票不存在（改签） | 车票不存在 |
| 50062 | 已检票不能改签 | 已检票，无法改签 |
| 50063 | 只有已售车票能改签 | 该票状态不支持改签 |
| 50064 | 原班次已发车 | 班车已发车，无法改签 |
| 50065 | 目标班次不存在 | 目标班次不存在 |
| 50066 | 改签仅限同线路 | **只能改签到同一线路的其他班次** |
| 50071 | 车票不存在（检票） | 票号不存在 |
| 50072 | 已检票不能重复检票 | 该票已检票 |
| 50073 | 只有已售车票能检票 | 该票状态不支持检票 |
| 50081 | 班次不存在（停班） | 班次不存在 |
| 50082 | 只有待发车能停班 | 该班次已发车，无法停班 |

### 5.7 枚举值（**必须原样使用，多一个字都不行**）

| 字段 | 取值 |
|---|---|
| 班次状态 `service.status` | `待发车` `已发车` `已停班` `已取消` |
| 订单状态 `ticket_order.pay_status` | `待支付` `已支付` `已取消` `已退款` |
| 车票状态 `ticket.status` | `已锁定` `已售` `已检票` `已退票` `已改签` `已取消` |
| 渠道 `ticket_order.channel` | `窗口` `网站` `自助机` |
| 支付方式 `payment.pay_method` | `现金` `微信` `支付宝` `银行卡` `模拟支付` |
| 运输方式 `line.transport_mode` | `公路` `铁路` |
| 通知类型 `service_notice.notice_type` | `停班` `改点` `换车` |
| 角色编码 `sys_role.role_code` | `ADMIN` `CLERK` `DISPATCHER` `PASSENGER` |

### 5.8 业务状态流转（实现页面时按这个来）

```
订单：待支付 ──支付──> 已支付 ──全退──> 已退款
        └──超时──> 已取消

车票：已锁定 ──支付──> 已售 ──检票──> 已检票
                        ├──退票──> 已退票
                        ├──改签──> 已改签
                        └──超时──> 已取消
```

### 5.9 登录与角色

用户表 `sys_user`，口令字段 `pwd_hash` 存 MD5。
种子数据里所有用户口令都是 `123456`，MD5 值 `e10adc3949ba59abbe56e057f20f883e`。
登录名 `user01` ~ `user50`：

- `user01` → 管理员
- `user02` ~ `user26` → 售票员（窗口 WIN01~WIN06）
- `user27` ~ `user46` → 调度员
- `user47` ~ `user50` → 检票员（闸机 GATE1~GATE4）

---

## 六、待完成任务清单

### P0-1　Flask 应用骨架（0.5 天）

```
app/
├─ app.py              路由
├─ db.py               连接池与调用封装
├─ config.py           连接串、密钥
├─ templates/          Jinja2 模板
└─ static/             Bootstrap 5 + Chart.js（**下载到本地，不要用 CDN**）
```

**为什么不用 CDN**：答辩教室可能断网，CDN 一断图表和样式全白。

验收：能登录、按角色跳到不同首页。

### P0-2　乘客端（1 天）

| 页面 | 调用 | 要点 |
|---|---|---|
| 查询页 | `sp_QueryTimetable` | 选出发站 / 到达站 / 日期 |
| 车次列表 | 同上 | 显示发车时间、余票、票价 |
| 订单确认 | `sp_CreateOrder` + `sp_AddTicket` | 显示座位号、票价、携童人数 |
| 模拟支付 | `sp_PayOrder` | 点"确认支付"直接成功 |
| 电子客票 | 查 `vw_TicketDetail` | 显示票号、座位号、二维码 |

### P0-3　售票员端（1 天）

窗口售票（`sp_SellTicket`）、退票（`sp_RefundTicket`，显示手续费）、改签（`sp_ChangeTicket`，显示差价）、检票（`sp_CheckIn`）。

### P0-4　调度员端（0.5 天）

班次列表、停班（`sp_StopService`）、票价调整（改 `fare_rule`）。

### P0-5　报表（0.5 天）

四张图，数据来自四个视图，用 Chart.js 画：

| 报表 | 视图 |
|---|---|
| 售票日结 | `vw_ClerkDailySales` |
| 班次上座率 | `vw_ServiceLoadFactor` |
| 退票统计 | `vw_RefundSummary` |
| 线路营收排行 | `vw_ServiceLoadFactor` + 聚合 |

### P1　报告配套

- 截图 18 张（清单见 `docs/报告骨架.md` 图 11~图 18）
- Visio 图 9 张（图 1~图 10）
- 20 张字段说明三线表（照 `01_schema.sql` 抄）
- 补 `docs/报告骨架.md` 里所有【待填】

### P2　加分项

- 性能测试：有/无索引对比、COUNT vs 预计算表对比
- APScheduler 超时释放（每 30 秒调 `sp_ReleaseExpiredOrders`）

---

## 七、编码约定（避免返工）

1. **所有写操作走存储过程**，Python 层不开显式事务；
2. 参数化查询，禁止字符串拼 SQL（防注入，也防中文引号问题）；
3. 金额一律用 `Decimal`，不要用 `float`（否则 0.1+0.2≠0.3）；
4. 日期用 `datetime.date`，`TIME(0)` 列用字符串 `'08:00'` 传；
5. 页面路由用中文注释标明角色，如 `# 售票员-窗口售票`；
6. 每个页面右上角显示当前登录人姓名与角色，答辩演示时方便切换。

---

## 八、容易踩的坑

| 现象 | 原因 | 解决 |
|---|---|---|
| `IM002 未找到数据源名称` | 没装 ODBC Driver 18 | 装驱动，或改用 Driver 17 |
| `SSL Provider: 证书链不信任` | 驱动 18 强制加密 | 连接串加 `TrustServerCertificate=yes` |
| 中文存进去变问号 | 连接串设了 `charset=utf8` | 删掉 charset，nvarchar 用 str 传即可 |
| 调度任务执行两次 | Flask 调试模式双进程 | `app.run(debug=True, use_reloader=False)` |
| 查 `ticket` 报拒绝权限 | 用 `u_clerk` 登录了 | 应用连接用 Windows 身份（dbo 权限），权限演示单独做 |
| 支付后余票没变 | 票还是"已锁定" | 检查是否调用了 `sp_PayOrder`（它会改状态，触发器随之生效） |
| `07_seed.sql` 重跑后数据翻倍 | 上次中断 | 从头完整重跑 07，开头会清空 |

---

## 九、交接确认清单

给接手同学，逐项打勾：

- [ ] 已装 SQL Server Express + SSMS，能连上 `localhost\SQLEXPRESS`
- [ ] 已装 ODBC Driver 18，`pyodbc.drivers()` 能看到
- [ ] 7 个脚本按序执行完毕，无报错
- [ ] 第四节 7 个验证点全部通过
- [ ] 跑过 `db/README.md` 里的 6 个演示场景，理解区间售票与席位复用
- [ ] 能解释"为什么余票用 MAX 而不是 SUM"
- [ ] 能解释"为什么区间重叠判断是 `from_seq < to_seq AND to_seq > from_seq`"
- [ ] 明确知道**不能自己写 INSERT INTO ticket**
- [ ] 已通读 `docs/报告骨架.md`，知道自己要补哪些内容
