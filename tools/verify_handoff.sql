-- 只读交接核验。使用可以查看架构与业务数据的维护账号连接本机售票库。
USE StationTicketingDB;
SET NOCOUNT ON;

SELECT DB_NAME() AS database_name, CONVERT(varchar(40),SERVERPROPERTY('ProductVersion')) AS version,
       GETDATE() AS checked_at;

-- 01、02、05 中单独创建的索引与主键、唯一约束的支持索引分开计算。
SELECT
    (SELECT COUNT(*) FROM sys.tables WHERE is_ms_shipped=0) AS base_tables,
    (SELECT COUNT(*) FROM sys.views WHERE is_ms_shipped=0) AS views_count,
    (SELECT COUNT(*) FROM sys.procedures WHERE is_ms_shipped=0) AS procedures_count,
    (SELECT COUNT(*) FROM sys.objects WHERE type IN ('FN','IF','TF') AND is_ms_shipped=0) AS functions_count,
    (SELECT COUNT(*) FROM sys.triggers WHERE parent_class=1 AND is_ms_shipped=0) AS triggers_count,
    (SELECT COUNT(*) FROM sys.sequences) AS sequences_count,
    (SELECT COUNT(*) FROM sys.indexes i JOIN sys.tables t ON t.object_id=i.object_id
      WHERE i.index_id>0 AND i.is_primary_key=0 AND i.is_unique_constraint=0
        AND i.is_hypothetical=0 AND t.is_ms_shipped=0) AS explicit_indexes;

-- 每张基本表的实际行数，按行数升序。
SELECT * FROM (
    SELECT 'business_code' AS table_name, COUNT_BIG(*) AS row_count FROM dbo.business_code
    UNION ALL
    SELECT 'station', COUNT_BIG(*) FROM dbo.station
    UNION ALL
    SELECT 'line', COUNT_BIG(*) FROM dbo.line
    UNION ALL
    SELECT 'line_station', COUNT_BIG(*) FROM dbo.line_station
    UNION ALL
    SELECT 'vehicle', COUNT_BIG(*) FROM dbo.vehicle
    UNION ALL
    SELECT 'fare_rule', COUNT_BIG(*) FROM dbo.fare_rule
    UNION ALL
    SELECT 'sys_user', COUNT_BIG(*) FROM dbo.sys_user
    UNION ALL
    SELECT 'service', COUNT_BIG(*) FROM dbo.service
    UNION ALL
    SELECT 'service_seat', COUNT_BIG(*) FROM dbo.service_seat
    UNION ALL
    SELECT 'service_notice', COUNT_BIG(*) FROM dbo.service_notice
    UNION ALL
    SELECT 'segment_occupancy', COUNT_BIG(*) FROM dbo.segment_occupancy
    UNION ALL
    SELECT 'passenger', COUNT_BIG(*) FROM dbo.passenger
    UNION ALL
    SELECT 'ticket_order', COUNT_BIG(*) FROM dbo.ticket_order
    UNION ALL
    SELECT 'ticket', COUNT_BIG(*) FROM dbo.ticket
    UNION ALL
    SELECT 'payment', COUNT_BIG(*) FROM dbo.payment
    UNION ALL
    SELECT 'refund', COUNT_BIG(*) FROM dbo.refund
    UNION ALL
    SELECT 'checkin', COUNT_BIG(*) FROM dbo.checkin
    UNION ALL
    SELECT 'oplog', COUNT_BIG(*) FROM dbo.oplog
) counts ORDER BY row_count,table_name;

SELECT r.name AS db_role, u.name AS db_user
FROM sys.database_role_members m
JOIN sys.database_principals r ON r.principal_id=m.role_principal_id
JOIN sys.database_principals u ON u.principal_id=m.member_principal_id
WHERE r.name LIKE 'db[_]ticket[_]%' ORDER BY r.name;

-- 时刻、可售性与区段槽位。班次始发后仍可能有可售的中途站。
SELECT MIN(depart_date) AS first_departure, MAX(depart_date) AS last_departure,
       COUNT(*) AS future_services
FROM dbo.vw_ServiceStops b JOIN dbo.service s ON s.service_id=b.service_id
WHERE b.seq_no=1 AND b.status=N'待发车' AND b.stop_at>SYSDATETIME();

WITH stops AS (
    SELECT ls.*, LAG(arrive_offset_min) OVER (PARTITION BY line_id ORDER BY seq_no) AS prev_time,
           LAG(distance_from_start) OVER (PARTITION BY line_id ORDER BY seq_no) AS prev_distance,
           ROW_NUMBER() OVER (PARTITION BY line_id ORDER BY seq_no) AS expected_seq,
           MAX(seq_no) OVER (PARTITION BY line_id) AS last_seq
    FROM dbo.line_station ls
)
SELECT COUNT(*) AS invalid_routes FROM dbo.line l
WHERE NOT EXISTS (SELECT 1 FROM stops x WHERE x.line_id=l.line_id)
   OR EXISTS (
    SELECT 1 FROM stops x WHERE x.line_id=l.line_id AND (
        x.seq_no<>x.expected_seq OR x.arrive_offset_min<=x.prev_time OR x.distance_from_start<=x.prev_distance
        OR (x.seq_no=1 AND (x.arrive_offset_min<>0 OR x.distance_from_start<>0 OR x.station_id<>l.start_station_id))
        OR (x.seq_no=x.last_seq AND (x.distance_from_start<>l.total_distance OR x.station_id<>l.end_station_id))
    )
);

SELECT COUNT(*) AS missing_segments
FROM dbo.service s
JOIN dbo.line_station a ON a.line_id=s.line_id
JOIN dbo.line_station b ON b.line_id=a.line_id AND b.seq_no=a.seq_no+1
LEFT JOIN dbo.segment_occupancy o ON o.service_id=s.service_id AND o.segment_no=a.seq_no
WHERE o.service_id IS NULL;

SELECT COUNT(*) AS overlapping_pairs
FROM dbo.ticket a JOIN dbo.ticket b
    ON a.ticket_id<b.ticket_id AND a.service_id=b.service_id AND a.seat_no=b.seat_no
   AND a.from_seq<b.to_seq AND a.to_seq>b.from_seq
WHERE a.status IN (N'已锁定',N'已售',N'已检票')
  AND b.status IN (N'已锁定',N'已售',N'已检票');

-- 应返回零行差异。此过程仅用临时表对账。
EXEC dbo.sp_CheckConsistency;

-- 全库累计口径，不要求单日净收款等于跨日的线路净营收。
SELECT
    (SELECT COALESCE(SUM(amount),0) FROM dbo.payment WHERE pay_status=N'成功') AS signed_paid,
    (SELECT COALESCE(SUM(refund_amount),0) FROM dbo.refund) AS refunded,
    (SELECT COALESCE(SUM(total_amount),0) FROM dbo.vw_ClerkDailySales) AS net_cash,
    (SELECT COALESCE(SUM(revenue),0) FROM dbo.vw_LineRevenue) AS line_net,
    (SELECT COUNT(*) FROM dbo.vw_ServiceLoadFactor WHERE load_rate NOT BETWEEN 0 AND 100) AS invalid_load;

-- 先按席位统计，再关联票量，避免区间复用导致席位数翻倍。
WITH inventory AS (
    SELECT l.transport_mode,st.type_name,COUNT(DISTINCT s.service_id) AS services,COUNT(*) AS seats
    FROM dbo.service s JOIN dbo.line l ON l.line_id=s.line_id
    JOIN dbo.service_seat ss ON ss.service_id=s.service_id
    JOIN dbo.seat_type st ON st.seat_type_id=ss.seat_type_id
    GROUP BY l.transport_mode,st.type_name
), issued AS (
    SELECT l.transport_mode,d.seat_type,COUNT(*) AS tickets FROM dbo.vw_TicketDetail d
    JOIN dbo.line l ON l.line_id=d.line_id GROUP BY l.transport_mode,d.seat_type
)
SELECT i.*,COALESCE(t.tickets,0) AS tickets FROM inventory i LEFT JOIN issued t
  ON t.transport_mode=i.transport_mode AND t.seat_type=i.type_name;

SELECT COUNT(*) AS invalid_seat_plans
FROM dbo.service s JOIN dbo.vehicle v ON v.vehicle_id=s.vehicle_id
JOIN dbo.line l ON l.line_id=s.line_id
WHERE l.transport_mode<>v.transport_mode
   OR v.seat_capacity<>(SELECT COUNT(*) FROM dbo.service_seat ss WHERE ss.service_id=s.service_id)
   OR EXISTS (SELECT 1 FROM dbo.service_seat ss WHERE ss.service_id=s.service_id AND
        ((l.transport_mode=N'公路' AND ss.seat_type_id<>1) OR (l.transport_mode=N'铁路' AND ss.seat_type_id=1)));
