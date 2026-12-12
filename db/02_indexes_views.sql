USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO
/* ============================================================================
   车站售票管理系统 —— 数据库结构脚本（第 2 部分：索引与视图）
   对应报告：4.3 视图设计、5.3 物理结构优化
   ============================================================================ */


/* ============================================================================
   一、索引设计
   ----------------------------------------------------------------------------
   设计原则：
   1) 只为"高频且能收敛扫描范围"的查询建索引，不为"低选择性的状态列单列"建索引；
   2) 复合索引按"等值列在前、范围列在后"排列；
   3) 已经由 UNIQUE 约束隐含索引的列组合不再重复建立（见文末说明）。
   ============================================================================ */

/* 1) 区间冲突检测索引 —— 全系统最热的查询。
      每售一张票都要判断"同班次、同座位是否存在区间重叠"，条件为：
          service_id = ? AND seat_no = ? AND from_seq < ? AND to_seq > ?
      该索引把扫描范围收敛到"某班次的某个座位"，通常只有 1~5 行。
      INCLUDE(status) 使判断是否"已退票/已取消"时无需回表。 */
CREATE INDEX IX_ticket_seat_range
    ON dbo.ticket (service_id, seat_no, from_seq, to_seq)
    INCLUDE (status);
GO

/* 2) 订单超时扫描索引 —— 供 sp_ReleaseExpiredOrders 使用。
      WHERE pay_status = N'待支付' AND expire_at <= SYSDATETIME()
      两列组合即可定位待处理订单，避免全表扫描。 */
CREATE INDEX IX_order_pay_expire
    ON dbo.ticket_order (pay_status, expire_at);
GO

/* 3) 按订单查票 —— 退票、整单取消、订单详情页均需要 */
CREATE INDEX IX_ticket_order
    ON dbo.ticket (order_id);
GO

/* 4) 按乘客查历史行程 —— 乘客端"我的订单"，时间倒序 */
CREATE INDEX IX_ticket_passenger
    ON dbo.ticket (passenger_id, created_at DESC);
GO

/* 5) 检票口按班次取待检票名单 */
CREATE INDEX IX_ticket_service_status
    ON dbo.ticket (service_id, status);
GO

/* 6) 售票员按日期查班次 —— "今日班次" 是窗口端打开率最高的页面 */
CREATE INDEX IX_service_date
    ON dbo.service (depart_date, depart_time)
    INCLUDE (line_id, status, vehicle_id);
GO

/* 7) 支付流水按订单 */
CREATE INDEX IX_payment_order
    ON dbo.payment (order_id);
GO

/* 退票表的 ticket_id 唯一约束已建立索引。 */

/* 8) 操作日志按时间倒序 —— 管理员审计页只取最近 N 条 */
CREATE INDEX IX_oplog_time
    ON dbo.oplog (log_time DESC);
GO

/* 9) 班次变更通知按班次 */
CREATE INDEX IX_notice_service
    ON dbo.service_notice (service_id);
GO

/* ----------------------------------------------------------------------------
   未单独建索引的说明（写进报告可作为"物理结构优化"的论述）：
   · line_station(line_id, seq_no) —— 已被 UQ_ls_seq 唯一约束隐含的索引覆盖，
     重复建立只会增加写入开销；
   · fare_rule(line_id, seat_type_id, from_seq, to_seq) —— 同理由 UQ_fr_key 覆盖；
   · service_seat(service_id, seat_no) —— 由 UQ_seat_no 覆盖；
   · passenger(id_card) —— 由 UQ_passenger_id 覆盖。
   结论：唯一约束在 SQL Server 中会自动创建唯一索引，应避免"约束 + 索引"重复定义。
   ---------------------------------------------------------------------------- */


/* ============================================================================
   二、视图设计
   ----------------------------------------------------------------------------
   视图的三类作用（对应报告 4.3 节逐一说明）：
   1) 简单性：时刻表、车票明细均涉及 6~10 张表的连接，封装后业务层只写单表查询；
   2) 安全性：对外只授予视图权限而不授予基表权限，乘客端视图不暴露身份证号；
   3) 逻辑数据独立性：基表结构调整时只需修改视图定义，应用代码不受影响。
   ============================================================================ */

/* 视图 1：班次时刻表（乘客端查询入口） */
CREATE OR ALTER VIEW dbo.vw_ServiceTimetable
AS
SELECT  s.service_id,
        s.service_code,
        l.line_code,
        l.line_name,
        l.transport_mode,
        ss.station_name  AS start_station,
        es.station_name  AS end_station,
        s.depart_date,
        s.depart_time,
        v.seat_capacity AS total_seats,
        s.status,
        l.total_distance,
        v.vehicle_no
FROM dbo.service      s
JOIN dbo.line         l  ON l.line_id      = s.line_id
JOIN dbo.vehicle      v  ON v.vehicle_id   = s.vehicle_id
JOIN dbo.station      ss ON ss.station_id  = l.start_station_id
JOIN dbo.station      es ON es.station_id  = l.end_station_id;
GO

/* 经停站时刻统一按始发日期和时间推算，可跨日。演示数据不另计停站时长。 */
CREATE OR ALTER VIEW dbo.vw_ServiceStops AS
SELECT s.service_id, s.service_code, s.line_id, s.status, ls.station_id, ls.seq_no,
       ls.distance_from_start,
       DATEADD(MINUTE,ls.arrive_offset_min,
          DATEADD(SECOND,DATEDIFF(SECOND,CAST('00:00' AS time),s.depart_time),
                  CAST(s.depart_date AS datetime2(0)))) AS stop_at
FROM dbo.service s JOIN dbo.line_station ls ON ls.line_id=s.line_id;
GO

/* 视图 2：车票明细（售票员、检票员、退票窗口共用）
      LEFT JOIN 座位表，以支持"无座票"（seat_no 为 NULL）的场景 */
CREATE OR ALTER VIEW dbo.vw_TicketDetail
AS
SELECT  t.ticket_id,
        t.ticket_no,
        o.order_no, o.order_id, o.order_type,
        s.service_id, s.line_id,
        orig.stop_at AS board_at, dest.stop_at AS arrive_at,
        dest.distance_from_start-orig.distance_from_start AS distance,
        o.channel,
        o.pay_status,
        s.service_code,
        s.depart_date,
        s.depart_time,
        l.line_name,
        fs.station_name  AS from_station,
        ts.station_name  AS to_station,
        t.from_seq,
        t.to_seq,
        t.fare,
        t.free_child_count,
        t.status,
        p.passenger_name,
        p.id_card,
        p.phone,
        sty.type_name    AS seat_type,
        tty.type_name    AS ticket_type,
        seat.seat_no,
        u.user_name      AS seller,
        t.created_at,
        c.checkin_time AS checked_at
FROM dbo.ticket       t
JOIN dbo.ticket_order o   ON o.order_id       = t.order_id
JOIN dbo.service      s   ON s.service_id     = t.service_id
JOIN dbo.line         l   ON l.line_id        = s.line_id
JOIN dbo.vw_ServiceStops orig ON orig.service_id=s.service_id AND orig.seq_no=t.from_seq
JOIN dbo.vw_ServiceStops dest ON dest.service_id=s.service_id AND dest.seq_no=t.to_seq
JOIN dbo.station fs ON fs.station_id=orig.station_id
JOIN dbo.station ts ON ts.station_id=dest.station_id
JOIN dbo.passenger p ON p.passenger_id=t.passenger_id
JOIN dbo.ticket_type tty ON tty.ticket_type_id=t.ticket_type_id
LEFT JOIN dbo.service_seat seat ON seat.service_id=t.service_id AND seat.seat_no=t.seat_no
LEFT JOIN dbo.seat_type sty ON sty.seat_type_id=seat.seat_type_id
LEFT JOIN dbo.checkin c ON c.ticket_id=t.ticket_id
LEFT JOIN dbo.sys_user     u    ON u.user_id    = o.user_id;
GO

/* 视图 3：售票员日结报表（报表一：按窗口、按日汇总） */
CREATE OR ALTER VIEW dbo.vw_ClerkDailySales
AS
WITH cash AS (
    -- 一笔支付只入账一次，团体订单不能按人数重复汇总。
    SELECT o.user_id, o.channel, CAST(p.pay_time AS date) AS sale_date,
           p.amount AS amount, 0 AS refund_count
    FROM dbo.payment p JOIN dbo.ticket_order o ON o.order_id=p.order_id
    WHERE p.pay_status=N'成功'
    UNION ALL
    SELECT COALESCE(r.operator_id,o.user_id), o.channel, CAST(r.refund_time AS date),
           -r.refund_amount, 1
    FROM dbo.refund r JOIN dbo.ticket t ON t.ticket_id=r.ticket_id
    JOIN dbo.ticket_order o ON o.order_id=t.order_id
)
SELECT ISNULL(u.user_name,N'网站') AS clerk_name,c.channel,c.sale_date,
       SUM(c.amount) AS total_amount,SUM(c.refund_count) AS refund_count
FROM cash c LEFT JOIN dbo.sys_user u ON u.user_id=c.user_id
GROUP BY c.user_id,u.user_name,c.channel,c.sale_date;
GO

/* 上座率取最繁忙区段的已售、已检票人数，不计临时锁座。 */
CREATE OR ALTER VIEW dbo.vw_ServiceLoadFactor AS
WITH segments AS (
    SELECT seg.service_id,seg.segment_no,COUNT(t.ticket_id) AS passengers
    FROM dbo.segment_occupancy seg
    LEFT JOIN dbo.ticket t ON t.service_id=seg.service_id
        AND t.from_seq<=seg.segment_no AND t.to_seq>seg.segment_no
        AND t.status IN (N'已售',N'已检票')
    GROUP BY seg.service_id,seg.segment_no
)
SELECT s.service_id,s.service_code,l.line_name,s.depart_date,s.depart_time,
       v.seat_capacity AS total_seats,COALESCE(p.peak,0) AS peak_sold,
       CAST(COALESCE(p.peak,0)*100.0/v.seat_capacity AS decimal(5,2)) AS load_rate
FROM dbo.service s
JOIN dbo.line l ON l.line_id=s.line_id
JOIN dbo.vehicle v ON v.vehicle_id=s.vehicle_id
LEFT JOIN (SELECT service_id,MAX(passengers) AS peak FROM segments GROUP BY service_id) p
    ON p.service_id=s.service_id;
GO

/* 视图 5：退票统计（报表四：按日、按线路） */
CREATE OR ALTER VIEW dbo.vw_RefundSummary
AS
SELECT  CAST(r.refund_time AS DATE) AS refund_date,
        l.line_name,
        COUNT(*)                    AS refund_count,
        SUM(r.refund_fee)           AS fee_total,
        SUM(r.refund_amount)        AS refund_total
FROM dbo.refund  r
JOIN dbo.ticket  t ON t.ticket_id  = r.ticket_id
JOIN dbo.service s ON s.service_id = t.service_id
JOIN dbo.line    l ON l.line_id    = s.line_id
GROUP BY CAST(r.refund_time AS DATE), l.line_name;
GO

/* ----------------------------------------------------------------------------
   可选加分项：将 vw_ServiceLoadFactor 改造为"索引视图"（物化视图），
   可为 COUNT 聚合建唯一聚集索引，查询直接读物化结果。
   演示时若时间充裕再启用，本节暂不创建，以免增加答辩现场的依赖。
   ---------------------------------------------------------------------------- */

PRINT N'索引与视图创建完成。';
GO
