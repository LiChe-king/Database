/* ============================================================================
   车站售票管理系统 —— 数据库结构脚本（第 7 部分：测试数据加载）
   对应报告：7.1 加载测试数据
   ----------------------------------------------------------------------------
   说明：
   1) 本脚本先清空业务表（按外键依赖逆序），再重新灌数据，可重复执行；
   2) 车票数据不是硬编码的，而是调用 sp_CreateOrder / sp_AddTicket / sp_PayOrder
      等存储过程生成，因此数据天然满足"区间不重叠"约束，且顺带验证了这些过程；
   3) 票号与订单号来自 SEQUENCE，脚本开头会将其重置，保证多次执行结果一致。
   ============================================================================ */

USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO
SET NOCOUNT ON;
GO

/* ----------------------------------------------------------------------------
   一、清空数据（按外键依赖逆序）
   ---------------------------------------------------------------------------- */
DELETE FROM dbo.oplog;
DELETE FROM dbo.checkin;
DELETE FROM dbo.refund;
DELETE FROM dbo.payment;
DELETE FROM dbo.ticket;
DELETE FROM dbo.ticket_order;
DELETE FROM dbo.passenger;
DELETE FROM dbo.service_notice;
DELETE FROM dbo.segment_occupancy;
DELETE FROM dbo.service_seat;
DELETE FROM dbo.service;
DELETE FROM dbo.fare_rule;
DELETE FROM dbo.line_station;
DELETE FROM dbo.line;
DELETE FROM dbo.vehicle;
DELETE FROM dbo.sys_user;
DELETE FROM dbo.station;
DELETE FROM dbo.business_code;
GO

IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.station') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.station',       RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.line') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.line',          RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.line_station') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.line_station',  RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.vehicle') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.vehicle',       RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.sys_user') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.sys_user',      RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.service') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.service',       RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.service_seat') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.service_seat',  RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.fare_rule') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.fare_rule',     RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.passenger') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.passenger',     RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.ticket_order') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.ticket_order',  RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.ticket') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.ticket',        RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.payment') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.payment',       RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.refund') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.refund',        RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.checkin') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.checkin',       RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.service_notice') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.service_notice',RESEED, 0) WITH NO_INFOMSGS;
IF EXISTS (SELECT 1 FROM sys.identity_columns WHERE object_id=OBJECT_ID('dbo.oplog') AND last_value IS NOT NULL) DBCC CHECKIDENT ('dbo.oplog',         RESEED, 0) WITH NO_INFOMSGS;
GO

ALTER SEQUENCE dbo.seq_ticket_no RESTART WITH 1;
ALTER SEQUENCE dbo.seq_order_no  RESTART WITH 1;
GO


/* ----------------------------------------------------------------------------
   二、业务字典
   ---------------------------------------------------------------------------- */
INSERT dbo.business_code(category,item_id,item_name,factor,description) VALUES
('seat',1,N'普通座',1.00,N'公路客车标准座椅'),
('seat',2,N'硬座',0.90,N'铁路硬座'),
('seat',3,N'软座',1.30,N'铁路软座'),
('seat',4,N'硬卧',1.60,N'铁路硬卧'),
('seat',5,N'软卧',2.20,N'铁路软卧'),
('seat',6,N'商务座',3.00,N'铁路商务座');

INSERT dbo.business_code(category,item_id,item_name,factor,needs_seat,description) VALUES
('ticket_type',1,N'成人票',1.00,1,N'全价票'),
('ticket_type',2,N'儿童票',0.50,1,N'身高 1.2~1.5 米，占座'),
('ticket_type',3,N'优待票',0.50,1,N'伤残军人、伤残警察等'),
('ticket_type',4,N'免票儿童',0.00,0,N'随行不占座，仅作记录');

INSERT dbo.business_code(category,item_id,item_name,role_code,description) VALUES
('role',1,N'系统管理员','ADMIN',N'维护用户、权限、基础数据'),
('role',2,N'售票员','CLERK',N'售票、退票、改签、检票'),
('role',3,N'调度员','DISPATCHER',N'班次、车辆、票价'),
('role',4,N'乘客','PASSENGER',N'自助查询与购票');
GO
INSERT dbo.business_code(category,item_id,item_name) VALUES
('transport',1,N'公路'), ('transport',2,N'铁路'),
('grade',1,N'一级'), ('grade',2,N'二级'), ('grade',3,N'三级'),
('service_status',1,N'待发车'), ('service_status',2,N'已发车'), ('service_status',3,N'已停班'), ('service_status',4,N'已取消'),
('notice',1,N'停班'), ('notice',2,N'改点'), ('notice',3,N'换车'),
('channel',1,N'窗口'), ('channel',2,N'网站'), ('channel',3,N'自助机'),
('order_type',1,N'普通'), ('order_type',2,N'团体'),
('order_status',1,N'待支付'), ('order_status',2,N'已支付'), ('order_status',3,N'已取消'), ('order_status',4,N'已退款'),
('ticket_status',1,N'已锁定'), ('ticket_status',2,N'已售'), ('ticket_status',3,N'已检票'), ('ticket_status',4,N'已退票'), ('ticket_status',5,N'已改签'), ('ticket_status',6,N'已取消'),
('payment_method',1,N'现金'), ('payment_method',2,N'微信'), ('payment_method',3,N'支付宝'), ('payment_method',4,N'银行卡'), ('payment_method',5,N'模拟支付'),
('payment_status',1,N'成功'), ('payment_status',2,N'失败'),
('preference',1,N'无'), ('preference',2,N'靠窗'), ('preference',3,N'过道');
GO

/* 三、车站（52 个） */
INSERT INTO dbo.station (station_name, city, station_grade) VALUES
(N'南宁埌东汽车站', N'南宁', N'一级'), (N'南宁江南汽车站', N'南宁', N'一级'),
(N'柳州汽车总站',   N'柳州', N'一级'), (N'桂林汽车总站',   N'桂林', N'一级'),
(N'梧州汽车站',     N'梧州', N'二级'), (N'北海汽车总站',   N'北海', N'二级'),
(N'防城港汽车站',   N'防城港', N'二级'), (N'钦州汽车总站', N'钦州', N'二级'),
(N'贵港汽车站',     N'贵港', N'二级'), (N'玉林汽车总站',   N'玉林', N'二级'),
(N'百色汽车站',     N'百色', N'二级'), (N'贺州汽车站',     N'贺州', N'二级'),
(N'河池汽车站',     N'河池', N'二级'), (N'崇左汽车站',     N'崇左', N'二级'),
(N'武鸣汽车站', N'南宁', N'三级'), (N'隆安汽车站', N'南宁', N'三级'),
(N'马山汽车站', N'南宁', N'三级'), (N'上林汽车站', N'南宁', N'三级'),
(N'宾阳汽车站', N'南宁', N'三级'), (N'横州汽车站', N'南宁', N'三级'),
(N'柳江汽车站', N'柳州', N'三级'), (N'柳城汽车站', N'柳州', N'三级'),
(N'鹿寨汽车站', N'柳州', N'三级'), (N'融安汽车站', N'柳州', N'三级'),
(N'融水汽车站', N'柳州', N'三级'), (N'三江汽车站', N'柳州', N'三级'),
(N'临桂汽车站', N'桂林', N'三级'), (N'灵川汽车站', N'桂林', N'三级'),
(N'全州汽车站', N'桂林', N'三级'), (N'兴安汽车站', N'桂林', N'三级'),
(N'永福汽车站', N'桂林', N'三级'), (N'阳朔汽车站', N'桂林', N'三级'),
(N'荔浦汽车站', N'桂林', N'三级'), (N'龙胜汽车站', N'桂林', N'三级'),
(N'资源汽车站', N'桂林', N'三级'), (N'平乐汽车站', N'桂林', N'三级'),
(N'恭城汽车站', N'桂林', N'三级'), (N'岑溪汽车站', N'梧州', N'三级'),
(N'藤县汽车站', N'梧州', N'三级'), (N'蒙山汽车站', N'梧州', N'三级'),
(N'合浦汽车站', N'北海', N'三级'), (N'上思汽车站', N'防城港', N'三级'),
(N'东兴汽车站', N'防城港', N'三级'), (N'灵山汽车站', N'钦州', N'三级'),
(N'浦北汽车站', N'钦州', N'三级'), (N'平南汽车站', N'贵港', N'三级'),
(N'桂平汽车站', N'贵港', N'三级'), (N'容县汽车站', N'玉林', N'三级'),
(N'陆川汽车站', N'玉林', N'三级'), (N'博白汽车站', N'玉林', N'三级'),
(N'田阳汽车站', N'百色', N'三级'), (N'平果汽车站', N'百色', N'三级');
GO


/* ----------------------------------------------------------------------------
   四、线路（50 条）与线路站点（每条 6 站，共 300 条）
   ---------------------------------------------------------------------------- */
DECLARE @i INT = 1, @k INT, @st INT, @st_name NVARCHAR(50),
        @mode NVARCHAR(10), @code VARCHAR(20), @name NVARCHAR(60),
        @start_name NVARCHAR(50), @end_name NVARCHAR(50),
        @dist DECIMAL(8,2), @rate DECIMAL(6,4), @line_id INT;

WHILE @i <= 50
BEGIN
    SET @mode = CASE WHEN @i <= 35 THEN N'公路' ELSE N'铁路' END;
    SET @rate = CASE WHEN @i <= 35 THEN 0.28 ELSE 0.45 END;
    SET @code = CASE WHEN @i <= 35 THEN 'GL' + RIGHT('00' + CAST(@i AS VARCHAR(2)), 2)
                     ELSE 'TL' + RIGHT('00' + CAST(@i - 35 AS VARCHAR(2)), 2) END;
    SET @dist = 5 * 88.0 + @i;          -- 与第 6 站的累计里程保持一致

    SET @st = ((@i - 1) % 52) + 1;
    SELECT @start_name = station_name FROM dbo.station WHERE station_id = @st;
    SET @st = ((@i + 4) % 52) + 1;
    SELECT @end_name = station_name FROM dbo.station WHERE station_id = @st;
    SET @name = @start_name + N'—' + @end_name;

    INSERT INTO dbo.line (line_code, line_name, transport_mode, start_station_id,
                          end_station_id, total_distance, base_rate)
    VALUES (@code, @name, @mode,
            ((@i - 1) % 52) + 1,
            ((@i + 4) % 52) + 1,
            @dist, @rate);

    SET @line_id = CAST(SCOPE_IDENTITY() AS INT);

    SET @k = 0;
    WHILE @k <= 5
    BEGIN
        SET @st = ((@i - 1 + @k) % 52) + 1;
        INSERT INTO dbo.line_station (line_id, station_id, seq_no, arrive_offset_min, distance_from_start)
        VALUES (@line_id, @st, @k + 1, @k * 75 + (@i % 3) * 5, @k * 88.0 + @i);
        SET @k = @k + 1;
    END

    SET @i = @i + 1;
END
GO
PRINT N'线路与站点数据完成。';
GO


/* ----------------------------------------------------------------------------
   五、车辆（60 台）
   ---------------------------------------------------------------------------- */
DECLARE @v INT = 1, @cap INT, @vtype NVARCHAR(30), @vno VARCHAR(20), @vmode NVARCHAR(10);
WHILE @v <= 60
BEGIN
    IF @v <= 45
    BEGIN
        SET @vmode = N'公路';
        SET @cap   = CASE WHEN @v % 3 = 0 THEN 49 WHEN @v % 5 = 0 THEN 55 ELSE 45 END;
        SET @vtype = CASE WHEN @v % 3 = 0 THEN N'大型高一级客车' WHEN @v % 5 = 0 THEN N'大型高二级客车'
                          ELSE N'大型中级客车' END;
        SET @vno   = '桂A' + RIGHT('0000' + CAST(10000 + @v AS VARCHAR(5)), 5);
    END
    ELSE
    BEGIN
        SET @vmode = N'铁路';
        SET @cap   = 60;
        SET @vtype = N'CRH380A 动车组';
        SET @vno   = 'CRH' + RIGHT('0000' + CAST(3800 + @v AS VARCHAR(5)), 4);
    END

    INSERT INTO dbo.vehicle (vehicle_no, vehicle_type, transport_mode, seat_capacity)
    VALUES (@vno, @vtype, @vmode, @cap);

    SET @v = @v + 1;
END
GO
PRINT N'车辆数据完成。';
GO


/* ----------------------------------------------------------------------------
   六、系统用户（50 个：1 管理员 + 25 售票员 + 20 调度员 + 4 检票员）
   ---------------------------------------------------------------------------- */
DECLARE @u INT = 1, @role INT, @uname NVARCHAR(20), @win VARCHAR(10);
WHILE @u <= 50
BEGIN
    IF @u = 1          SET @role = 1;
    ELSE IF @u <= 26   SET @role = 2;
    ELSE IF @u <= 46   SET @role = 3;
    ELSE               SET @role = 2;      -- 检票员复用售票员角色

    SET @uname = SUBSTRING(N'赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏水窦章云苏潘葛奚范彭郎', ((@u - 1) % 50) + 1, 1)
               + SUBSTRING(N'伟芳娜秀英敏静丽强磊军洋勇艳杰涛明超霞平刚桂', ((@u * 7) % 25) + 1, 1);

    SET @win = CASE WHEN @role = 2 AND @u <= 26 THEN 'WIN' + RIGHT('00' + CAST(((@u - 1) % 6) + 1 AS VARCHAR(2)), 2)
                    WHEN @u > 46 THEN 'GATE' + CAST(@u - 46 AS VARCHAR(2))
                    ELSE NULL END;

    INSERT INTO dbo.sys_user (login_name, user_name, pwd_hash, role_id, window_no)
    VALUES ('user' + RIGHT('00' + CAST(@u AS VARCHAR(2)), 2), @uname,
            'e10adc3949ba59abbe56e057f20f883e', @role, @win);   -- 口令 123456 的 MD5

    SET @u = @u + 1;
END
GO
PRINT N'系统用户数据完成。';
GO


/* ----------------------------------------------------------------------------
   七、票价规则（60 条：旺季上浮，演示"票价变动"）
   ---------------------------------------------------------------------------- */
DECLARE @l INT = 1, @stype INT, @pair INT, @fs INT, @ts INT, @base DECIMAL(8,2);
WHILE @l <= 10
BEGIN
    SET @stype = 1;
    WHILE @stype <= 3
    BEGIN
        SET @pair = 1;
        WHILE @pair <= 2
        BEGIN
            SET @fs = CASE WHEN @pair = 1 THEN 1 ELSE 2 END;
            SET @ts = CASE WHEN @pair = 1 THEN 6 ELSE 5 END;

            SELECT @base = ROUND((ls2.distance_from_start - ls1.distance_from_start)
                                 * l.base_rate * st.price_factor, 2)
              FROM dbo.line l
              JOIN dbo.line_station ls1 ON ls1.line_id = l.line_id AND ls1.seq_no = @fs
              JOIN dbo.line_station ls2 ON ls2.line_id = l.line_id AND ls2.seq_no = @ts
              JOIN dbo.seat_type st ON st.seat_type_id = @stype
             WHERE l.line_id = @l;

            INSERT INTO dbo.fare_rule (line_id, seat_type_id, from_seq, to_seq, fare,
                                       valid_from, valid_to, remark)
            VALUES (@l, @stype, @fs, @ts, ROUND(@base * 1.15, 2),
                    '2026-12-01', '2027-02-28', N'春运期间上浮 15%');

            SET @pair = @pair + 1;
        END
        SET @stype = @stype + 1;
    END
    SET @l = @l + 1;
END
GO
PRINT N'票价规则数据完成。';
GO


/* ----------------------------------------------------------------------------
   八、班次（10 条线路 × 5 天 × 2 班 = 100 个），自动生成座位与区段槽位
   ---------------------------------------------------------------------------- */
DECLARE @d INT = 1, @t INT, @lid INT, @vid INT, @sid INT, @stype2 INT,
        @mode2 NVARCHAR(10), @dept_date DATE, @dept_time TIME(0), @line_cnt INT = 10;

WHILE @d <= 5
BEGIN
    SET @dept_date = DATEADD(DAY, @d, CAST(SYSDATETIME() AS DATE));
    SET @lid = 1;
    WHILE @lid <= @line_cnt
    BEGIN
        SELECT @mode2 = transport_mode FROM dbo.line WHERE line_id = @lid;
        SET @stype2 = CASE WHEN @mode2 = N'公路' THEN 1 ELSE 2 END;
        SET @vid = CASE WHEN @mode2 = N'公路' THEN ((@lid - 1) % 45) + 1
                        ELSE 45 + ((@lid - 1) % 15) + 1 END;

        SET @t = 0;
        WHILE @t <= 1
        BEGIN
            SET @dept_time = CASE WHEN @t = 0 THEN CAST('08:00:00' AS TIME(0))
                                  ELSE CAST('14:30:00' AS TIME(0)) END;

            EXEC dbo.sp_CreateService
                 @line_id      = @lid,
                 @vehicle_id   = @vid,
                 @depart_date  = @dept_date,
                 @depart_time  = @dept_time,
                 @seat_type_id = @stype2,
                 @service_id   = @sid OUTPUT;

            SET @t = @t + 1;
        END
        SET @lid = @lid + 1;
    END
    SET @d = @d + 1;
END
GO
PRINT N'班次与座位数据完成。';
GO


/* ----------------------------------------------------------------------------
   九、乘客（300 人）
   ---------------------------------------------------------------------------- */
DECLARE @p INT = 1, @pname NVARCHAR(30);
WHILE @p <= 300
BEGIN
    SET @pname = SUBSTRING(N'赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏水窦章云苏潘葛奚范彭郎', ((@p - 1) % 50) + 1, 1)
               + SUBSTRING(N'伟芳娜秀英敏静丽强磊军洋勇艳杰涛明超霞平刚桂建国红梅兰玉凤华', ((@p * 11) % 28) + 1, 1);

    INSERT INTO dbo.passenger (id_card, passenger_name, gender, phone)
    VALUES ('45010219900101' + RIGHT('0000' + CAST(@p AS VARCHAR(4)), 4),
            @pname,
            CASE WHEN @p % 2 = 0 THEN 'M' ELSE 'F' END,
            '138' + RIGHT('00000000' + CAST(10000000 + @p AS VARCHAR(8)), 8));

    SET @p = @p + 1;
END
GO
PRINT N'乘客数据完成。';
GO


/* ----------------------------------------------------------------------------
   十、订单、车票、支付、检票、退票
   ----------------------------------------------------------------------------
   每个班次生成 4 个订单、每个订单 2 张票：
       第一张 A→C（站序 1→3），第二张 C→F（站序 3→6）
   两段区间不重叠，可落在同一座位，正好复现"席位复用"。
   按 service_id % 10 分配不同状态，保证各状态都有数据：
       0~5 → 已支付·已售（60%）
       6~7 → 已支付·已检票（20%）
       8   → 待支付（10%）
       9   → 已支付后退票（10%）
   ---------------------------------------------------------------------------- */
DECLARE @svc INT, @mod INT, @kk INT, @pr1 BIGINT, @pr2 BIGINT,
        @ord BIGINT, @ono VARCHAR(32),
        @tk1 BIGINT, @tn1 VARCHAR(32), @fr1 DECIMAL(8,2), @sn1 VARCHAR(10),
        @tk2 BIGINT, @tn2 VARCHAR(32), @fr2 DECIMAL(8,2), @sn2 VARCHAR(10),
        @paid DECIMAL(10,2), @rrate DECIMAL(4,2), @rfee DECIMAL(8,2), @ramt DECIMAL(8,2);

DECLARE curSvc CURSOR LOCAL FAST_FORWARD FOR
    SELECT service_id FROM dbo.service ORDER BY service_id;
OPEN curSvc;
FETCH NEXT FROM curSvc INTO @svc;

WHILE @@FETCH_STATUS = 0
BEGIN
    SET @mod = @svc % 10;
    SET @kk = 1;

    WHILE @kk <= 4
    BEGIN
        SET @pr1 = ((@svc * 4 + @kk) % 300) + 1;
        SET @pr2 = (@pr1 % 300) + 1;

        EXEC dbo.sp_CreateOrder
             @channel = N'窗口', @user_id = 2, @order_type = N'普通',
             @order_id = @ord OUTPUT, @order_no = @ono OUTPUT;

        EXEC dbo.sp_AddTicket
             @order_id = @ord, @service_id = @svc, @from_seq = 1, @to_seq = 3,
             @passenger_id = @pr1, @ticket_type_id = 1, @prefer = N'无',
             @ticket_id = @tk1 OUTPUT, @ticket_no = @tn1 OUTPUT,
             @fare = @fr1 OUTPUT, @seat_no = @sn1 OUTPUT;

        EXEC dbo.sp_AddTicket
             @order_id = @ord, @service_id = @svc, @from_seq = 3, @to_seq = 6,
             @passenger_id = @pr2, @ticket_type_id = 1, @prefer = N'无',
             @ticket_id = @tk2 OUTPUT, @ticket_no = @tn2 OUTPUT,
             @fare = @fr2 OUTPUT, @seat_no = @sn2 OUTPUT;

        IF @mod = 8
        BEGIN
            /* 待支付：每两个订单中有一个设为已过期，稍后由释放过程回收 */
            IF @kk % 2 = 0
                UPDATE dbo.ticket_order
                   SET expire_at = DATEADD(MINUTE, -1, SYSDATETIME())
                 WHERE order_id = @ord;
        END
        ELSE
        BEGIN
            EXEC dbo.sp_PayOrder @order_id = @ord, @pay_amount = @paid OUTPUT;

            IF @mod IN (6, 7)
            BEGIN
                EXEC dbo.sp_CheckIn @ticket_no = @tn1, @gate_no = N'1号闸机', @operator_id = 47;
                EXEC dbo.sp_CheckIn @ticket_no = @tn2, @gate_no = N'1号闸机', @operator_id = 47;
            END
            ELSE IF @mod = 9
            BEGIN
                EXEC dbo.sp_RefundTicket
                     @ticket_id = @tk1, @operator_id = 2, @reason = N'行程变更',
                     @refund_rate = @rrate OUTPUT, @refund_fee = @rfee OUTPUT,
                     @refund_amount = @ramt OUTPUT;

                EXEC dbo.sp_RefundTicket
                     @ticket_id = @tk2, @operator_id = 2, @reason = N'行程变更',
                     @refund_rate = @rrate OUTPUT, @refund_fee = @rfee OUTPUT,
                     @refund_amount = @ramt OUTPUT;
            END
        END

        SET @kk = @kk + 1;
    END

    FETCH NEXT FROM curSvc INTO @svc;
END

CLOSE curSvc;
DEALLOCATE curSvc;
GO
PRINT N'订单与车票数据完成。';
GO


/* ----------------------------------------------------------------------------
   十一、触发一次超时释放，把过期未支付订单清零（同时演示该机制）
   ---------------------------------------------------------------------------- */
DECLARE @rel INT;
EXEC dbo.sp_ReleaseExpiredOrders @released = @rel OUTPUT;
PRINT N'已释放超时订单：' + CAST(@rel AS VARCHAR(10)) + N' 个';
GO


/* ----------------------------------------------------------------------------
   十二、班次变更通知（60 条）与操作日志（300 条）
   ---------------------------------------------------------------------------- */
INSERT INTO dbo.service_notice (service_id, notice_type, old_value, new_value, content, created_by)
SELECT TOP (60)
       s.service_id, N'改点',
       CONVERT(VARCHAR(8), s.depart_time, 108),
       CONVERT(VARCHAR(8), DATEADD(MINUTE, 15, s.depart_time), 108),
       N'班次 ' + s.service_code + N' 发车时间调整，请留意站内广播。',
       27
  FROM dbo.service AS s
 ORDER BY s.service_id;
GO

INSERT INTO dbo.oplog (user_id, action, target, detail)
SELECT TOP (300)
       CASE WHEN t.ticket_id % 3 = 0 THEN 3 ELSE 2 END,
       CASE t.status WHEN N'已退票' THEN N'退票'
                     WHEN N'已检票' THEN N'检票'
                     WHEN N'已改签' THEN N'改签'
                     ELSE N'售票' END,
       t.ticket_no,
       N'车票状态：' + t.status
  FROM dbo.ticket AS t
 ORDER BY t.ticket_id;
GO


/* ----------------------------------------------------------------------------
   十三、数据量与一致性校验
   ---------------------------------------------------------------------------- */
SELECT N'station'            AS table_name, COUNT(*) AS row_cnt FROM dbo.station
UNION ALL SELECT N'business_code',     COUNT(*) FROM dbo.business_code
UNION ALL SELECT N'line',              COUNT(*) FROM dbo.line
UNION ALL SELECT N'line_station',      COUNT(*) FROM dbo.line_station
UNION ALL SELECT N'vehicle',           COUNT(*) FROM dbo.vehicle
UNION ALL SELECT N'fare_rule',         COUNT(*) FROM dbo.fare_rule
UNION ALL SELECT N'sys_user',          COUNT(*) FROM dbo.sys_user
UNION ALL SELECT N'service',           COUNT(*) FROM dbo.service
UNION ALL SELECT N'service_seat',      COUNT(*) FROM dbo.service_seat
UNION ALL SELECT N'segment_occupancy', COUNT(*) FROM dbo.segment_occupancy
UNION ALL SELECT N'service_notice',    COUNT(*) FROM dbo.service_notice
UNION ALL SELECT N'passenger',         COUNT(*) FROM dbo.passenger
UNION ALL SELECT N'ticket_order',      COUNT(*) FROM dbo.ticket_order
UNION ALL SELECT N'ticket',            COUNT(*) FROM dbo.ticket
UNION ALL SELECT N'payment',           COUNT(*) FROM dbo.payment
UNION ALL SELECT N'refund',            COUNT(*) FROM dbo.refund
UNION ALL SELECT N'checkin',           COUNT(*) FROM dbo.checkin
UNION ALL SELECT N'oplog',             COUNT(*) FROM dbo.oplog
ORDER BY table_name;
GO

EXEC dbo.sp_CheckConsistency;
GO

PRINT N'测试数据加载完成。';
GO
