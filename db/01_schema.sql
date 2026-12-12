/* ============================================================================
   车站售票管理系统 —— 数据库结构脚本（第 1 部分：建库与建表）
   目标平台：Microsoft SQL Server 2022 及以上（T-SQL）
   编码约定：中文一律用 NVARCHAR，避免排序规则导致的乱码
   对应报告：5.4 数据库实施
   ----------------------------------------------------------------------------
   设计要点：
   1) 线路站点表以"站序 seq_no"作为区间售票的骨架，任意两站构成一个 O-D 区间；
   2) 车票表记录 (班次, 座位, 上车站序, 下车站序)，用站序大小判断区间是否重叠；
   3) 班次区段占用表为预计算表，由触发器维护，用于区段统计和对账；
   4) 携童免票儿童以 ticket.free_child_count 字段承载（每张全票限 1 名），
      不占用座位、不单独成票，随主票一起退票与改签；
   5) 票种表预留 needs_seat 字段，使模型能够承载"无座票"，业务逻辑暂不启用。
   ============================================================================ */

IF DB_ID(N'StationTicketingDB') IS NULL
    CREATE DATABASE StationTicketingDB;
GO

USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO

/* 如需重建数据库，请手动执行下面两行（脚本不自动删除，防止误删数据）
USE master;
DROP DATABASE StationTicketingDB;
*/


/* ============================================================================
   一、基础数据
   ============================================================================ */

-- 业务字典：同一类别内，编号与名称各自唯一。
CREATE TABLE dbo.business_code (
    category    varchar(24)   NOT NULL,
    item_id     int           NOT NULL,
    item_name   nvarchar(20)  NOT NULL,
    factor      decimal(4,2)  NULL,
    needs_seat  bit           NULL,
    role_code   varchar(20)   NULL,
    description nvarchar(200) NULL,
    CONSTRAINT PK_business_code PRIMARY KEY (category, item_id),
    CONSTRAINT UQ_business_name UNIQUE (category, item_name),
    CONSTRAINT CK_business_seat_factor CHECK (category <> 'seat' OR (factor IS NOT NULL AND factor > 0)),
    CONSTRAINT CK_business_discount CHECK (category <> 'ticket_type' OR
        (needs_seat IS NOT NULL AND factor IS NOT NULL AND factor BETWEEN 0 AND 1))
);
GO
CREATE UNIQUE INDEX UX_business_role ON dbo.business_code(role_code) WHERE role_code IS NOT NULL;
GO
CREATE OR ALTER VIEW dbo.seat_type AS
SELECT item_id AS seat_type_id, item_name AS type_name, factor AS price_factor, description
FROM dbo.business_code WHERE category='seat';
GO
CREATE OR ALTER VIEW dbo.ticket_type AS
SELECT item_id AS ticket_type_id, item_name AS type_name, factor AS discount_rate, needs_seat, description
FROM dbo.business_code WHERE category='ticket_type';
GO
CREATE OR ALTER VIEW dbo.sys_role AS
SELECT item_id AS role_id, role_code, item_name AS role_name,
       CAST('db_ticket_' + LOWER(role_code) AS varchar(30)) AS db_role, description
FROM dbo.business_code WHERE category='role';
GO

/* 1. 车站 */
CREATE TABLE dbo.station (
    station_id      INT IDENTITY(1,1) NOT NULL,
    station_name    NVARCHAR(50)  NOT NULL,              -- 车站名称
    city            NVARCHAR(50)  NOT NULL,              -- 所在城市
    station_grade   NVARCHAR(20)  NULL,                  -- 站级：一级/二级/三级
    is_active       BIT           NOT NULL CONSTRAINT DF_station_active  DEFAULT(1),
    created_at      DATETIME2(0)  NOT NULL CONSTRAINT DF_station_created DEFAULT(SYSDATETIME()),
    station_grade_category AS CONVERT(varchar(24),'grade') PERSISTED,
    CONSTRAINT FK_station_station_grade FOREIGN KEY (station_grade_category, station_grade)
        REFERENCES dbo.business_code(category, item_name),
    CONSTRAINT PK_station      PRIMARY KEY (station_id),
    CONSTRAINT UQ_station_name UNIQUE (station_name)
);
GO

/* 2. 线路：一条线路对应一个方向上的运营区段，如"南宁—桂林" */
CREATE TABLE dbo.line (
    line_id             INT IDENTITY(1,1) NOT NULL,
    line_code           VARCHAR(20)   NOT NULL,          -- 线路编码，如 GL001
    line_name           NVARCHAR(50)  NOT NULL,          -- 线路名称
    transport_mode      NVARCHAR(20)  NOT NULL,          -- 运输方式：公路 / 铁路
    start_station_id    INT           NOT NULL,          -- 起点站
    end_station_id      INT           NOT NULL,          -- 终点站
    total_distance      DECIMAL(8,2)  NOT NULL,          -- 全程里程（公里）
    base_rate           DECIMAL(6,4)  NOT NULL,          -- 基准费率（元/人公里）
    is_active           BIT           NOT NULL CONSTRAINT DF_line_active DEFAULT(1),
    created_at          DATETIME2(0)  NOT NULL CONSTRAINT DF_line_created DEFAULT(SYSDATETIME()),
    transport_mode_category AS CONVERT(varchar(24),'transport') PERSISTED,
    CONSTRAINT PK_line            PRIMARY KEY (line_id),
    CONSTRAINT UQ_line_code       UNIQUE (line_code),
    CONSTRAINT FK_line_start      FOREIGN KEY (start_station_id) REFERENCES dbo.station(station_id),
    CONSTRAINT FK_line_end        FOREIGN KEY (end_station_id)   REFERENCES dbo.station(station_id),
    CONSTRAINT FK_line_transport_mode FOREIGN KEY (transport_mode_category, transport_mode)
        REFERENCES dbo.business_code(category, item_name),
    CONSTRAINT CK_line_distance   CHECK (total_distance > 0),
    CONSTRAINT CK_line_rate       CHECK (base_rate > 0),
    CONSTRAINT CK_line_stations   CHECK (start_station_id <> end_station_id)
);
GO

/* 3. 线路站点：区间售票的骨架。seq_no 从 1 开始连续编号，
     任意两个站序 (i, j) 且 i < j 即构成一个可售区间 */
CREATE TABLE dbo.line_station (
    line_station_id     INT IDENTITY(1,1) NOT NULL,
    line_id             INT           NOT NULL,
    station_id          INT           NOT NULL,
    seq_no              INT           NOT NULL,          -- 站序，从 1 起
    arrive_offset_min   INT           NOT NULL,          -- 距始发站发车的分钟数
    distance_from_start DECIMAL(8,2)  NOT NULL,          -- 距始发站累计里程
    CONSTRAINT PK_line_station      PRIMARY KEY (line_station_id),
    CONSTRAINT FK_ls_line           FOREIGN KEY (line_id)    REFERENCES dbo.line(line_id),
    CONSTRAINT FK_ls_station        FOREIGN KEY (station_id) REFERENCES dbo.station(station_id),
    CONSTRAINT UQ_ls_seq            UNIQUE (line_id, seq_no),
    CONSTRAINT UQ_ls_station        UNIQUE (line_id, station_id),
    CONSTRAINT CK_ls_seq            CHECK (seq_no >= 1),
    CONSTRAINT CK_ls_distance       CHECK (distance_from_start >= 0),
    CONSTRAINT CK_ls_offset         CHECK (arrive_offset_min >= 0)
);
GO

/* 4. 车辆（公路班车）／编组（铁路车底） */
CREATE TABLE dbo.vehicle (
    vehicle_id      INT IDENTITY(1,1) NOT NULL,
    vehicle_no      VARCHAR(20)   NOT NULL,              -- 车牌号 / 车底编号
    vehicle_type    NVARCHAR(30)  NOT NULL,              -- 大型高一级客车 / CRH380A
    transport_mode  NVARCHAR(20)  NOT NULL,              -- 公路 / 铁路
    seat_capacity   INT           NOT NULL,              -- 核定定员
    is_active       BIT           NOT NULL CONSTRAINT DF_vehicle_active DEFAULT(1),
    transport_mode_category AS CONVERT(varchar(24),'transport') PERSISTED,
    CONSTRAINT PK_vehicle       PRIMARY KEY (vehicle_id),
    CONSTRAINT UQ_vehicle_no    UNIQUE (vehicle_no),
    CONSTRAINT FK_vehicle_transport_mode FOREIGN KEY (transport_mode_category, transport_mode)
        REFERENCES dbo.business_code(category, item_name),
    CONSTRAINT CK_vehicle_cap   CHECK (seat_capacity > 0)
);
GO

/* 5. 票价规则：仅存"特殊定价"，其余区间由"里程 × 费率 × 系数"自动计算。
       record_type 为"季节上浮"时用 valid_from / valid_to 限定生效区间。 */
CREATE TABLE dbo.fare_rule (
    fare_rule_id    INT IDENTITY(1,1) NOT NULL,
    line_id         INT           NOT NULL,
    seat_type_id    INT           NOT NULL,
    from_seq        INT           NOT NULL,
    to_seq          INT           NOT NULL,
    fare            DECIMAL(8,2)  NOT NULL,              -- 执行票价（元）
    valid_from      DATE          NULL,
    valid_to        DATE          NULL,
    remark          NVARCHAR(100) NULL,
    seat_type_id_category AS CONVERT(varchar(24),'seat') PERSISTED,
    CONSTRAINT PK_fare_rule     PRIMARY KEY (fare_rule_id),
    CONSTRAINT FK_fr_line       FOREIGN KEY (line_id)      REFERENCES dbo.line(line_id),
    CONSTRAINT FK_fare_rule_seat_type_id FOREIGN KEY (seat_type_id_category, seat_type_id)
        REFERENCES dbo.business_code(category, item_id),
    CONSTRAINT CK_fr_seq        CHECK (from_seq < to_seq),
    CONSTRAINT CK_fr_fare       CHECK (fare >= 0),
    CONSTRAINT CK_fr_valid      CHECK (valid_to IS NULL OR valid_from IS NULL OR valid_to >= valid_from),
    CONSTRAINT UQ_fr_key        UNIQUE (line_id, seat_type_id, from_seq, to_seq, valid_from)
);
GO


/* ============================================================================
   二、系统与权限
   ============================================================================ */

/* 6. 系统用户（工作人员，不含乘客；乘客信息单独存于 passenger 表） */
CREATE TABLE dbo.sys_user (
    user_id     INT IDENTITY(1,1) NOT NULL,
    login_name  VARCHAR(20)   NOT NULL,                  -- 登录名
    user_name   NVARCHAR(20)  NOT NULL,                  -- 姓名
    pwd_hash    VARCHAR(64)   NOT NULL,                  -- 口令散列（不存明文）
    role_id     INT           NOT NULL,
    window_no   VARCHAR(10)   NULL,                      -- 售票窗口号 / 检票口号
    is_active   BIT           NOT NULL CONSTRAINT DF_user_active DEFAULT(1),
    last_login  DATETIME2(0)  NULL,
    created_at  DATETIME2(0)  NOT NULL CONSTRAINT DF_user_created DEFAULT(SYSDATETIME()),
    role_id_category AS CONVERT(varchar(24),'role') PERSISTED,
    CONSTRAINT PK_sys_user     PRIMARY KEY (user_id),
    CONSTRAINT UQ_user_login   UNIQUE (login_name),
    CONSTRAINT FK_sys_user_role_id FOREIGN KEY (role_id_category, role_id)
        REFERENCES dbo.business_code(category, item_id)
);
GO


/* ============================================================================
   三、运营（班次与座位）
   ============================================================================ */

/* 7. 班次：线路在某一天的具体一趟车。定员从关联车辆取得 */
CREATE TABLE dbo.service (
    service_id      INT IDENTITY(1,1) NOT NULL,
    service_code    VARCHAR(30)   NOT NULL,              -- 班次号，如 20261205-GL001-0800
    line_id         INT           NOT NULL,
    vehicle_id      INT           NOT NULL,
    depart_date     DATE          NOT NULL,              -- 发车日期
    depart_time     TIME(0)       NOT NULL,              -- 发车时刻
    status          NVARCHAR(20)  NOT NULL CONSTRAINT DF_service_status DEFAULT(N'待发车'),
    created_at      DATETIME2(0)  NOT NULL CONSTRAINT DF_service_created DEFAULT(SYSDATETIME()),
    status_category AS CONVERT(varchar(24),'service_status') PERSISTED,
    CONSTRAINT PK_service       PRIMARY KEY (service_id),
    CONSTRAINT UQ_service_code  UNIQUE (service_code),
    CONSTRAINT UQ_service_slot  UNIQUE (line_id, depart_date, depart_time),
    CONSTRAINT FK_service_line  FOREIGN KEY (line_id)    REFERENCES dbo.line(line_id),
    CONSTRAINT FK_service_veh   FOREIGN KEY (vehicle_id) REFERENCES dbo.vehicle(vehicle_id),
    CONSTRAINT FK_service_status FOREIGN KEY (status_category, status)
        REFERENCES dbo.business_code(category, item_name)
);
GO

/* 8. 班次座位：每个班次按车型实例化出的座位。
       唯一约束保证同一班次内座位号不重复，是"绝不超售同一座位"的底线 */
CREATE TABLE dbo.service_seat (
    seat_id         BIGINT IDENTITY(1,1) NOT NULL,
    service_id      INT           NOT NULL,
    seat_no         VARCHAR(10)   NOT NULL,              -- 座位号，如 12A / 08
    seat_type_id    INT           NOT NULL,
    seat_type_id_category AS CONVERT(varchar(24),'seat') PERSISTED,
    CONSTRAINT PK_service_seat  PRIMARY KEY (seat_id),
    CONSTRAINT UQ_seat_no       UNIQUE (service_id, seat_no),
    CONSTRAINT FK_seat_service  FOREIGN KEY (service_id)   REFERENCES dbo.service(service_id),
    CONSTRAINT FK_service_seat_seat_type_id FOREIGN KEY (seat_type_id_category, seat_type_id)
        REFERENCES dbo.business_code(category, item_id)
);
GO

/* 9. 班次变更通知：调度员停班 / 改点 / 换车时给已购票乘客生成的通知记录 */
CREATE TABLE dbo.service_notice (
    notice_id       INT IDENTITY(1,1) NOT NULL,
    service_id      INT           NOT NULL,
    notice_type     NVARCHAR(20)  NOT NULL,              -- 停班 / 改点 / 换车
    old_value       NVARCHAR(100) NULL,
    new_value       NVARCHAR(100) NULL,
    content         NVARCHAR(200) NOT NULL,
    created_by      INT           NULL,
    created_at      DATETIME2(0)  NOT NULL CONSTRAINT DF_notice_created DEFAULT(SYSDATETIME()),
    notice_type_category AS CONVERT(varchar(24),'notice') PERSISTED,
    CONSTRAINT PK_service_notice PRIMARY KEY (notice_id),
    CONSTRAINT FK_notice_service FOREIGN KEY (service_id) REFERENCES dbo.service(service_id),
    CONSTRAINT FK_notice_user    FOREIGN KEY (created_by) REFERENCES dbo.sys_user(user_id),
    CONSTRAINT FK_service_notice_notice_type FOREIGN KEY (notice_type_category, notice_type)
        REFERENCES dbo.business_code(category, item_name)
);
GO

/* 10. 班次区段占用（预计算表）：一行代表一个相邻区段 [segment_no, segment_no+1)。
       由触发器在售票 / 退票时维护，用于统计每段的在车人数。 */
CREATE TABLE dbo.segment_occupancy (
    service_id      INT           NOT NULL,
    segment_no      INT           NOT NULL,              -- 区段编号，等于"上车站序"
    occupied_count  INT           NOT NULL CONSTRAINT DF_seg_occ DEFAULT(0),
    CONSTRAINT PK_segment_occ   PRIMARY KEY (service_id, segment_no),
    CONSTRAINT FK_seg_service   FOREIGN KEY (service_id) REFERENCES dbo.service(service_id),
    CONSTRAINT CK_seg_no        CHECK (segment_no >= 1),
    CONSTRAINT CK_seg_count     CHECK (occupied_count >= 0)
);
GO


/* ============================================================================
   四、交易（订单 / 车票 / 支付 / 退票）
   ============================================================================ */

/* 11. 乘客 */
CREATE TABLE dbo.passenger (
    passenger_id    BIGINT IDENTITY(1,1) NOT NULL,
    id_card         VARCHAR(18)   NOT NULL,              -- 身份证号（实名制）
    passenger_name  NVARCHAR(30)  NOT NULL,
    gender          CHAR(1)       NULL,
    phone           VARCHAR(20)   NULL,
    created_at      DATETIME2(0)  NOT NULL CONSTRAINT DF_passenger_created DEFAULT(SYSDATETIME()),
    CONSTRAINT PK_passenger     PRIMARY KEY (passenger_id),
    CONSTRAINT UQ_passenger_id  UNIQUE (id_card),
    CONSTRAINT CK_passenger_len CHECK (LEN(id_card) = 18),
    CONSTRAINT CK_passenger_sex CHECK (gender IS NULL OR gender IN ('M', 'F'))
);
GO

/* 12. 订单：一个订单可含多张票（团体票即一个订单多明细）。
        expire_at 为待支付超时时间，由应用层定时任务扫描释放 */
CREATE TABLE dbo.ticket_order (
    order_id        BIGINT IDENTITY(1,1) NOT NULL,
    order_no        VARCHAR(32)   NOT NULL,              -- 业务订单号
    user_id         INT           NULL,                  -- 窗口售票员，网站订单为 NULL
    channel         NVARCHAR(20)  NOT NULL,              -- 窗口 / 网站 / 自助机
    order_type      NVARCHAR(20)  NOT NULL CONSTRAINT DF_order_type DEFAULT(N'普通'),
    total_amount    DECIMAL(10,2) NOT NULL CONSTRAINT DF_order_amount DEFAULT(0),
    pay_status      NVARCHAR(20)  NOT NULL CONSTRAINT DF_order_pay DEFAULT(N'待支付'),
    created_at      DATETIME2(0)  NOT NULL CONSTRAINT DF_order_created DEFAULT(SYSDATETIME()),
    expire_at       DATETIME2(0)  NULL,                  -- 待支付订单的失效时刻
    paid_at         DATETIME2(0)  NULL,
    cancelled_at    DATETIME2(0)  NULL,
    channel_category AS CONVERT(varchar(24),'channel') PERSISTED,
    order_type_category AS CONVERT(varchar(24),'order_type') PERSISTED,
    pay_status_category AS CONVERT(varchar(24),'order_status') PERSISTED,
    CONSTRAINT PK_ticket_order   PRIMARY KEY (order_id),
    CONSTRAINT UQ_order_no       UNIQUE (order_no),
    CONSTRAINT FK_order_user     FOREIGN KEY (user_id) REFERENCES dbo.sys_user(user_id),
    CONSTRAINT FK_ticket_order_channel FOREIGN KEY (channel_category, channel)
        REFERENCES dbo.business_code(category, item_name),
    CONSTRAINT FK_ticket_order_order_type FOREIGN KEY (order_type_category, order_type)
        REFERENCES dbo.business_code(category, item_name),
    CONSTRAINT FK_ticket_order_pay_status FOREIGN KEY (pay_status_category, pay_status)
        REFERENCES dbo.business_code(category, item_name),
    CONSTRAINT CK_order_amount   CHECK (total_amount >= 0)
);
GO

/* 13. 车票 —— 系统的技术核心。
       (service_id, seat_no, from_seq, to_seq) 共同描述"谁占了哪个座位的哪一段"。
       区间重叠判定：from_seq < 请求的 to_seq AND to_seq > 请求的 from_seq */
CREATE TABLE dbo.ticket (
    ticket_id       BIGINT IDENTITY(1,1) NOT NULL,
    ticket_no       VARCHAR(32)   NOT NULL,              -- 票号
    order_id        BIGINT        NOT NULL,
    service_id      INT           NOT NULL,
    seat_no         VARCHAR(10)   NULL,                  -- 班次内的座位编号
    passenger_id    BIGINT        NOT NULL,
    from_seq        INT           NOT NULL,              -- 上车站序
    to_seq          INT           NOT NULL,              -- 下车站序
    ticket_type_id  INT           NOT NULL,
    fare            DECIMAL(8,2)  NOT NULL,              -- 实收票价
    /* 携童票：随行免票儿童（票价 0、不占座、不单独成票），仅记录人数。
       业务背景见《道路旅客运输及客运站管理规定》第 49 条；
       本系统不校验"每班不超过定员 10%"的名额上限，仅做记录与展示，
       退票 / 改签时随主票一并处理。 */
    free_child_count TINYINT      NOT NULL CONSTRAINT DF_ticket_child DEFAULT(0),
    status          NVARCHAR(20)  NOT NULL CONSTRAINT DF_ticket_status DEFAULT(N'已锁定'),
    created_at      DATETIME2(0)  NOT NULL CONSTRAINT DF_ticket_created DEFAULT(SYSDATETIME()),
    ticket_type_id_category AS CONVERT(varchar(24),'ticket_type') PERSISTED,
    status_category AS CONVERT(varchar(24),'ticket_status') PERSISTED,
    CONSTRAINT PK_ticket          PRIMARY KEY (ticket_id),
    CONSTRAINT UQ_ticket_no       UNIQUE (ticket_no),
    CONSTRAINT FK_ticket_order    FOREIGN KEY (order_id)       REFERENCES dbo.ticket_order(order_id),
    CONSTRAINT FK_ticket_service  FOREIGN KEY (service_id)     REFERENCES dbo.service(service_id),
    CONSTRAINT FK_ticket_seat     FOREIGN KEY (service_id, seat_no) REFERENCES dbo.service_seat(service_id, seat_no),
    CONSTRAINT FK_ticket_pass     FOREIGN KEY (passenger_id)   REFERENCES dbo.passenger(passenger_id),
    CONSTRAINT FK_ticket_ticket_type_id FOREIGN KEY (ticket_type_id_category, ticket_type_id)
        REFERENCES dbo.business_code(category, item_id),
    CONSTRAINT CK_ticket_seq      CHECK (from_seq >= 1 AND to_seq > from_seq),
    CONSTRAINT CK_ticket_fare     CHECK (fare >= 0),
    /* 携童规则由售票过程执行，业务上"每班免票儿童不超过定员 10%"属站务
       人工核验范畴，本系统不实现该校验（若需启用，在 sp_SellTicket 中增加聚合判断即可） */
    CONSTRAINT CK_ticket_child    CHECK (free_child_count >= 0),
    CONSTRAINT FK_ticket_status FOREIGN KEY (status_category, status)
        REFERENCES dbo.business_code(category, item_name)
);
GO

/* 14. 支付流水：假支付即直接写入一条"成功"记录，不接外部接口 */
CREATE TABLE dbo.payment (
    payment_id      BIGINT IDENTITY(1,1) NOT NULL,
    order_id        BIGINT        NOT NULL,
    pay_method      NVARCHAR(20)  NOT NULL,              -- 现金 / 微信 / 支付宝 / 银行卡 / 模拟支付
    amount          DECIMAL(10,2) NOT NULL,
    pay_status      NVARCHAR(20)  NOT NULL,              -- 成功 / 失败
    trade_no        VARCHAR(64)   NULL,                  -- 模拟流水号
    pay_time        DATETIME2(0)  NOT NULL CONSTRAINT DF_payment_time DEFAULT(SYSDATETIME()),
    pay_method_category AS CONVERT(varchar(24),'payment_method') PERSISTED,
    pay_status_category AS CONVERT(varchar(24),'payment_status') PERSISTED,
    CONSTRAINT PK_payment       PRIMARY KEY (payment_id),
    CONSTRAINT FK_payment_order FOREIGN KEY (order_id) REFERENCES dbo.ticket_order(order_id),
    CONSTRAINT FK_payment_pay_method FOREIGN KEY (pay_method_category, pay_method)
        REFERENCES dbo.business_code(category, item_name),
    CONSTRAINT FK_payment_pay_status FOREIGN KEY (pay_status_category, pay_status)
        REFERENCES dbo.business_code(category, item_name),
    CONSTRAINT CK_payment_amount CHECK (amount >= 0 OR
        (trade_no IS NOT NULL AND trade_no LIKE 'CHG-%' AND pay_method=N'模拟支付')) -- 改签退差额记负数
);
GO

/* 15. 退票记录：退票费率按开车前 2 小时分档（10% / 20%），开车后不退 */
CREATE TABLE dbo.refund (
    refund_id       BIGINT IDENTITY(1,1) NOT NULL,
    ticket_id       BIGINT        NOT NULL,
    refund_rate     DECIMAL(4,2)  NOT NULL,              -- 费率：0.10 / 0.20
    refund_fee      DECIMAL(8,2)  NOT NULL,              -- 手续费
    refund_amount   DECIMAL(8,2)  NOT NULL,              -- 实退金额
    reason          NVARCHAR(100) NULL,
    operator_id     INT           NULL,
    refund_time     DATETIME2(0)  NOT NULL CONSTRAINT DF_refund_time DEFAULT(SYSDATETIME()),
    CONSTRAINT UQ_refund_ticket UNIQUE (ticket_id),
    CONSTRAINT PK_refund          PRIMARY KEY (refund_id),
    CONSTRAINT FK_refund_ticket   FOREIGN KEY (ticket_id)   REFERENCES dbo.ticket(ticket_id),
    CONSTRAINT FK_refund_operator FOREIGN KEY (operator_id) REFERENCES dbo.sys_user(user_id),
    CONSTRAINT CK_refund_rate     CHECK (refund_rate >= 0 AND refund_rate <= 1),
    CONSTRAINT CK_refund_amount   CHECK (refund_fee >= 0 AND refund_amount >= 0)
);
GO

/* 16. 检票记录：一张票最多检一次，唯一约束防止重复检票 */
CREATE TABLE dbo.checkin (
    checkin_id      BIGINT IDENTITY(1,1) NOT NULL,
    ticket_id       BIGINT        NOT NULL,
    gate_no         VARCHAR(10)   NULL,
    operator_id     INT           NULL,
    checkin_time    DATETIME2(0)  NOT NULL CONSTRAINT DF_checkin_time DEFAULT(SYSDATETIME()),
    CONSTRAINT PK_checkin         PRIMARY KEY (checkin_id),
    CONSTRAINT UQ_checkin_ticket  UNIQUE (ticket_id),
    CONSTRAINT FK_checkin_ticket  FOREIGN KEY (ticket_id)   REFERENCES dbo.ticket(ticket_id),
    CONSTRAINT FK_checkin_oper    FOREIGN KEY (operator_id) REFERENCES dbo.sys_user(user_id)
);
GO

/* 17. 操作日志 */
CREATE TABLE dbo.oplog (
    log_id      BIGINT IDENTITY(1,1) NOT NULL,
    user_id     INT           NULL,
    action      NVARCHAR(50)  NOT NULL,                  -- 售票 / 退票 / 改签 / 停班 ...
    target      NVARCHAR(50)  NULL,                      -- 操作对象，如票号
    detail      NVARCHAR(500) NULL,
    log_time    DATETIME2(0)  NOT NULL CONSTRAINT DF_log_time DEFAULT(SYSDATETIME()),
    CONSTRAINT PK_oplog      PRIMARY KEY (log_id),
    CONSTRAINT FK_oplog_user FOREIGN KEY (user_id) REFERENCES dbo.sys_user(user_id)
);
GO

PRINT N'数据库 StationTicketingDB 及 18 张表创建完成。';
GO
