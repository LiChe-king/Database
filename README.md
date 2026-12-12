# 车站售票管理系统

Flask + SQL Server 的区间售票课程项目。当前工作区已准备好虚拟环境、离线依赖和前端资源，并已在本机 SQL Server Express 实例初始化 `StationTicketingDB`。

## 在本机启动

在项目根目录打开 PowerShell，执行以下命令。

```powershell
.\.venv\Scripts\python.exe .\app\app.py
```

打开 [车站售票系统](http://127.0.0.1:5000/)。终端保持打开，按 Ctrl+C 退出。每隔 30 秒，应用调用存储过程释放超时订单。登录页分为乘客和工作人员两个入口。

| 身份 | 示例登录资料 | 可以办理的业务 |
|---|---|---|
| 乘客 | 身份证号 `450102199001010001`，手机号 `13810000001` | 查区间票、选座位偏好、下单、模拟支付、查订单和二维码客票 |
| 售票员 | `user02` | 窗口售票、团体订单、收款、按姓名或票号或线路查询、退票、改签、检票 |
| 调度员 | `user27` | 创建班次、改点、同定员换车、停班退款、调整区间票价 |
| 检票员 | `user47` | 按票号或扫描输入检票、查看各班次累计检票人数 |
| 管理员 | `user01` | 查看四张经营报表、维护既有基础资料及员工角色、查操作日志 |

种子工作人员口令均为 `123456`。乘客使用种子库中已有的证件号和预留手机号。团体购票的第二名示例乘客证件号为 `450102199001010002`。

## 走一遍购票流程

1. 从乘客入口登录。查询页默认选中南宁埌东汽车站至柳州汽车总站。种子班次分布在加载数据次日起的五天内。若已过期，可用调度员账号在“班次编排”中为南宁埌东汽车站到北海汽车总站的公路线路新增未来班次。
2. 展开一个班次，选择票种、座位偏好和携童人数，点击“下单占座”。在订单确认页核对区间、座位和票价。成人票可以携带一名不单独占座的免票儿童。
3. 点击“前往支付”和“确认支付”获取电子客票。在“订单”可重新打开自己的票。二维码内容为检票所需的票号。
4. 用售票员账号按票号检索，可在发车前退未检票的票，或改签到同线路其他班次。退票页返回手续费和实退金额，改签返回新票和差额。要演示检票，保留一张已售车票，切换检票员账号后输入票号。
5. 调度页的票价规则按线路、区间、席别和有效期匹配。调整只影响后续匹配该规则的购票。管理员可查看日结金额、班次上座率、退票张数、有效票面营收排行。售票日结沿用种子视图的开票金额口径。

## 项目文件

| 路径 | 用途 |
|---|---|
| `app/app.py`、`app/operations.py` | 页面路由、角色分流、业务办理与管理界面 |
| `app/db.py`、`app/config.py` | ODBC 连接、存储过程调用和应用配置 |
| `app/templates/`、`app/static/` | Jinja 模板、本地 Bootstrap 5、Chart.js、样式 |
| `db/01_*.sql` 至 `db/08_*.sql` | 表结构、索引与视图、触发器、查询、事务、权限、种子数据和应用接口 |
| `.venv/`、`.packages/` | 工作区虚拟环境、Windows x64 / CPython 3.11 对应的离线 wheel |
| `HANDOFF.md`、`db/README.md`、`docs/` | 原项目交接说明、数据库演示和课程报告素材 |

## 在另一台 Windows 电脑部署

需要 64 位 Python 3.11、SQL Server 2022 Express 或更新版本、ODBC Driver 18。以下步骤用于新实例，当前工作区日常使用只需执行启动命令。

**恢复项目内的 Python 环境**

```powershell
python -m venv .venv
New-Item -ItemType Directory -Force .work\pip | Out-Null
$env:TEMP = (Resolve-Path .work\pip).Path
$env:TMP = $env:TEMP
.\.venv\Scripts\python.exe -m pip install --no-cache-dir --no-index --find-links .\.packages -r requirements.txt
```

**初始化数据库**

使用有建库权限的 Windows 账号。在新实例上，通过 SSMS 按编号执行 01 至 08，或在项目根目录运行下列 PowerShell 命令。脚本 01 创建数据库和表，07 会清空业务数据并重新生成演示数据，已有业务数据的实例请勿重跑 07。

```powershell
$instance = '.\SQLEXPRESS'
foreach ($script in Get-ChildItem .\db\*.sql | Sort-Object Name) {
    sqlcmd -S $instance -E -C -b -f 65001 -i $script.FullName
    if ($LASTEXITCODE -ne 0) { throw "数据库初始化停在 $($script.Name)" }
}
```

默认采用 Windows 身份验证连接 `localhost\SQLEXPRESS`。其他实例可在启动前设置 `$env:STATION_SERVER`。可通过 `$env:STATION_SECRET` 设置持久会话密钥，默认重启应用后需重新登录。数据库文件由 SQL Server 实例管理。

## 数据库结构与余票计算

当前数据库有 18 张基本表。座位类型、票种、角色及其他业务选项共用 51 条字典记录。原有的 `seat_type`、`ticket_type` 和 `sys_role` 改为分类视图。各表数据量和关联关系见 [数据库脚本说明](db/README.md)。

车票使用班次和座位号关联班次座位，使用上下车站序定位线路站点。席别、检票时间、车辆定员从各自的来源表读取。成交价随票保存，后续调价不会改变历史票价。

时刻表、可选座位列表和实际售票共用 `fn_AvailableSeats`。只要同一座位在所选区间内有重叠的已锁定、已售或已检票记录，该座位就不能分配。区段占用峰值单独用于统计和对账。

## 验证记录

在本机 SQL Server 2025 Express 上完成迁移，18 张基本表各有至少 50 条记录。迁移保留 400 个订单、800 张车票和 160 条检票记录，区段占用对账无差异。两座车分段占用示例中，1A 占用第一段、1B 占用第二段，时刻表余票和全程可分配座位数均为 0。

