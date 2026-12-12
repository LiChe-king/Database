/* ============================================================================
   车站售票管理系统 —— 数据库结构脚本（第 4 部分：函数与查询类存储过程）
   对应报告：5.3 物理结构优化（函数设计、存储过程设计）
   ============================================================================ */

USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO


/* ============================================================================
   一、函数
   ============================================================================ */

/* 查询和售票共享固定座位集合。相邻区间允许复用同一座位。 */
CREATE OR ALTER FUNCTION dbo.fn_AvailableSeats (
    @service_id int, @from_seq int, @to_seq int
)
RETURNS TABLE
AS
RETURN
(
    SELECT ss.seat_id, ss.seat_no, ss.seat_type_id,
           CONVERT(bit, CASE WHEN RIGHT(ss.seat_no,1) IN ('A','D') THEN 1 ELSE 0 END) AS is_window,
           CONVERT(bit, CASE WHEN RIGHT(ss.seat_no,1) IN ('B','C') THEN 1 ELSE 0 END) AS is_aisle
    FROM dbo.service_seat ss
    WHERE ss.service_id=@service_id
      AND @from_seq>=1 AND @to_seq>@from_seq
      AND EXISTS (SELECT 1 FROM dbo.segment_occupancy seg
                  WHERE seg.service_id=ss.service_id AND seg.segment_no=@to_seq-1)
      AND NOT EXISTS (
          SELECT 1 FROM dbo.ticket t
          WHERE t.service_id=ss.service_id AND t.seat_no=ss.seat_no
            AND t.status IN (N'已锁定',N'已售',N'已检票')
            AND t.from_seq<@to_seq AND t.to_seq>@from_seq
      )
);
GO

/* 1) 峰值占用和全程可售座位分别统计。 */
CREATE OR ALTER FUNCTION dbo.fn_GetAvailability (
    @service_id int, @from_seq int, @to_seq int
)
RETURNS TABLE
AS
RETURN
(
    SELECT s.service_id, v.seat_capacity AS total_seats,
           ISNULL(MAX(o.occupied_count),0) AS max_occupied,
           (SELECT COUNT(*) FROM dbo.fn_AvailableSeats(@service_id,@from_seq,@to_seq)) AS remaining
    FROM dbo.service s
    JOIN dbo.vehicle v ON v.vehicle_id=s.vehicle_id
    LEFT JOIN dbo.segment_occupancy o ON o.service_id=s.service_id
        AND o.segment_no>=@from_seq AND o.segment_no<@to_seq
    WHERE s.service_id=@service_id AND @from_seq>=1 AND @to_seq>@from_seq
    GROUP BY s.service_id,v.seat_capacity
);
GO

/* 2) 票价计算（标量函数）
   ----------------------------------------------------------------------------
   默认按"区间里程 × 基准费率 × 座位类型系数 × 票种折扣"计算；
   若 fare_rule 中存在该 O-D 的特殊定价（且在有效期内），则以特殊定价为准。
   这样任意两个经停站之间都能自动出价，不必维护 N² 条价目记录。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dbo.fn_CalcFare (
    @line_id        INT,
    @from_seq       INT,
    @to_seq         INT,
    @seat_type_id   INT,
    @ticket_type_id INT,
    @travel_date    DATE
)
RETURNS DECIMAL(8,2)
AS
BEGIN
    DECLARE @distance DECIMAL(8,2),
            @rate     DECIMAL(6,4),
            @factor   DECIMAL(4,2),
            @discount DECIMAL(4,2),
            @override DECIMAL(8,2),
            @fare     DECIMAL(8,2);

    SELECT @distance = ls2.distance_from_start - ls1.distance_from_start
      FROM dbo.line_station AS ls1
      JOIN dbo.line_station AS ls2
        ON ls2.line_id = ls1.line_id
     WHERE ls1.line_id = @line_id
       AND ls1.seq_no  = @from_seq
       AND ls2.seq_no  = @to_seq;

    SELECT @rate     = base_rate     FROM dbo.line        WHERE line_id      = @line_id;
    SELECT @factor   = price_factor  FROM dbo.seat_type   WHERE seat_type_id = @seat_type_id;
    SELECT @discount = discount_rate FROM dbo.ticket_type WHERE ticket_type_id = @ticket_type_id;

    SELECT TOP (1) @override = fare
      FROM dbo.fare_rule
     WHERE line_id      = @line_id
       AND seat_type_id = @seat_type_id
       AND from_seq     = @from_seq
       AND to_seq       = @to_seq
       AND (valid_from IS NULL OR valid_from <= @travel_date)
       AND (valid_to   IS NULL OR valid_to   >= @travel_date)
     ORDER BY valid_from DESC;

    IF @override IS NOT NULL
        SET @fare = @override * ISNULL(@discount, 1);
    ELSE
        SET @fare = ISNULL(@distance, 0) * ISNULL(@rate, 0)
                  * ISNULL(@factor, 1) * ISNULL(@discount, 1);

    RETURN ROUND(ISNULL(@fare, 0), 2);
END
GO


/* ============================================================================
   二、班次与座位生成
   ============================================================================ */

/* 3) 生成班次座位 + 初始化区段占用
   ----------------------------------------------------------------------------
   座位编号规则：每排 4 座，编号为"排号 + A/B/C/D"（如 12A）。
   靠窗：每排首尾（A、D）；靠过道：每排中间两座（B、C）。
   该规则同时支撑"座位偏好"功能，与 12306 的 A/F 靠窗、C/D 过道的表述一致。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_GenServiceSeats
    @service_id   INT,
    @seat_type_id INT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @total       INT,
            @line_id     INT,
            @i           INT = 1,
            @row_no      INT,
            @pos         INT,
            @seat_no     VARCHAR(10),
            @station_cnt INT;

    SELECT @total=v.seat_capacity, @line_id=s.line_id
      FROM dbo.service s JOIN dbo.vehicle v ON v.vehicle_id=s.vehicle_id
     WHERE s.service_id=@service_id;

    IF @total IS NULL RETURN;                       -- 班次不存在
    IF EXISTS (SELECT 1 FROM dbo.service_seat WHERE service_id = @service_id) RETURN;  -- 幂等

    WHILE @i <= @total
    BEGIN
        SET @row_no = (@i - 1) / 4 + 1;
        SET @pos    = (@i - 1) % 4;                 -- 0=A 1=B 2=C 3=D
        SET @seat_no = CAST(@row_no AS VARCHAR(5)) + SUBSTRING('ABCD', @pos + 1, 1);
        INSERT INTO dbo.service_seat (service_id, seat_no, seat_type_id)
        VALUES (@service_id, @seat_no, @seat_type_id);

        SET @i = @i + 1;
    END

    /* 区段占用的"槽位"必须预先建好，触发器才能做增量更新。
       一条线路有 n 个站，则有 n−1 个相邻区段。 */
    SET @station_cnt = (SELECT COUNT(*) FROM dbo.line_station WHERE line_id = @line_id);

    INSERT INTO dbo.segment_occupancy (service_id, segment_no, occupied_count)
    SELECT @service_id, ls.seq_no, 0
      FROM dbo.line_station AS ls
     WHERE ls.line_id = @line_id
       AND ls.seq_no  < @station_cnt
       AND NOT EXISTS (SELECT 1 FROM dbo.segment_occupancy AS o
                        WHERE o.service_id = @service_id
                          AND o.segment_no = ls.seq_no);
END
GO


/* 4) 创建班次（自动生成座位与区段槽位） */
CREATE OR ALTER PROCEDURE dbo.sp_CreateService
    @line_id      INT,
    @vehicle_id   INT,
    @depart_date  DATE,
    @depart_time  TIME(0),
    @seat_type_id INT,
    @service_id   INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @code      VARCHAR(30),
            @cap       INT,
            @line_code VARCHAR(20),
            @hhmm      VARCHAR(5);

    IF @depart_date<CONVERT(date,GETDATE()) OR
       (@depart_date=CONVERT(date,GETDATE()) AND @depart_time<=CONVERT(time,GETDATE()))
        THROW 50107,N'请选择未来的发车时间。',1;
    SELECT @cap = seat_capacity FROM dbo.vehicle WHERE vehicle_id = @vehicle_id;
    SELECT @line_code = line_code FROM dbo.line   WHERE line_id    = @line_id;

    IF @cap IS NULL OR @line_code IS NULL
    BEGIN
        RAISERROR (N'线路或车辆不存在。', 16, 1);
        RETURN;
    END

    SET @hhmm = REPLACE(LEFT(CONVERT(VARCHAR(8), @depart_time, 108), 5), ':', '');
    SET @code = CONVERT(VARCHAR(8), @depart_date, 112) + '-' + @line_code + '-' + @hhmm;

    INSERT INTO dbo.service (service_code, line_id, vehicle_id, depart_date, depart_time, status)
    VALUES (@code, @line_id, @vehicle_id, @depart_date, @depart_time, N'待发车');

    SET @service_id = CAST(SCOPE_IDENTITY() AS INT);

    EXEC dbo.sp_GenServiceSeats @service_id = @service_id, @seat_type_id = @seat_type_id;
END
GO


/* ============================================================================
   三、查询类存储过程
   ============================================================================ */

/* 启动和跨日共用种子排班规则。已有排班的线路日期（含停班、改点）保持原样。 */
CREATE OR ALTER PROCEDURE dbo.sp_FillDemoServices
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @today date=CONVERT(date,GETDATE()),@day date,@line int,@id int,@clock time(0);
    BEGIN TRAN;
    DECLARE slots CURSOR LOCAL STATIC READ_ONLY FOR
        SELECT d.travel_day,l.line_id,h.clock
        FROM dbo.line l JOIN dbo.vehicle v ON v.vehicle_id=l.line_id AND v.transport_mode=l.transport_mode
        CROSS JOIN (VALUES (1),(2),(3),(4),(5)) n(day_no)
        CROSS APPLY (SELECT DATEADD(day,n.day_no,@today)) d(travel_day)
        CROSS JOIN (VALUES (CAST('08:00' AS time)),(CAST('14:30' AS time))) h(clock)
        WHERE l.line_code LIKE 'GL[0-9][0-9]' AND l.line_id BETWEEN 1 AND 10
          AND l.is_active=1 AND v.is_active=1
          AND NOT EXISTS (SELECT 1 FROM dbo.service s WITH (UPDLOCK,HOLDLOCK)
              WHERE s.depart_date=d.travel_day AND
                    (s.line_id=l.line_id OR (s.vehicle_id=v.vehicle_id AND s.depart_time=h.clock)))
        ORDER BY d.travel_day,l.line_id,h.clock;
    OPEN slots;
    FETCH NEXT FROM slots INTO @day,@line,@clock;
    WHILE @@FETCH_STATUS=0
    BEGIN
        EXEC dbo.sp_CreateService @line,@line,@day,@clock,1,@id OUTPUT;
        FETCH NEXT FROM slots INTO @day,@line,@clock;
    END;
    CLOSE slots;
    DEALLOCATE slots;
    COMMIT;
END;
GO

/* 5) 查询某区间内可售的座位
   ----------------------------------------------------------------------------
   核心是一个 NOT EXISTS 的相关子查询：只要存在与该区间重叠的占用票，
   该座位即不可售。判断条件 t.from_seq < @to_seq AND t.to_seq > @from_seq
   就是"两个半开区间相交"的经典写法。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_QueryAvailableSeats
    @service_id INT,
    @from_seq   INT,
    @to_seq     INT,
    @prefer     NVARCHAR(10) = N'无'
AS
BEGIN
    SET NOCOUNT ON;

    SELECT  ss.seat_id,
            ss.seat_no,
            ss.is_window,
            ss.is_aisle
      FROM  dbo.fn_AvailableSeats(@service_id,@from_seq,@to_seq) AS ss
     WHERE EXISTS (SELECT 1 FROM dbo.vw_ServiceStops WHERE service_id=@service_id
                   AND seq_no=@from_seq AND status IN (N'待发车',N'已发车') AND stop_at>SYSDATETIME())
     ORDER BY CASE WHEN @prefer = N'靠窗' AND ss.is_window = 1 THEN 0
                   WHEN @prefer = N'过道' AND ss.is_aisle  = 1 THEN 0
                   ELSE 1 END,
              ss.seat_id;
END
GO


/* 6) 时刻表 + 区间余票查询（乘客端主界面）
   ----------------------------------------------------------------------------
   CROSS APPLY 把"每个班次的余票"作为派生列展开，避免了游标逐行计算。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_QueryTimetable
    @from_station_id INT,
    @to_station_id   INT,
    @depart_date     DATE
AS
BEGIN
    SET NOCOUNT ON;

    SELECT b.service_id,b.service_code,l.line_name,l.transport_mode,
           b.stop_at AS board_at,e.stop_at AS arrive_at,
           b.seq_no AS from_seq,e.seq_no AS to_seq,
           dbo.fn_CalcFare(b.line_id,b.seq_no,e.seq_no,
                (SELECT TOP (1) seat_type_id FROM dbo.service_seat
                 WHERE service_id=b.service_id ORDER BY seat_id),1,@depart_date) AS adult_fare,
           a.max_occupied,a.remaining,a.total_seats,
           e.distance_from_start-b.distance_from_start AS distance
    FROM dbo.vw_ServiceStops b
    JOIN dbo.vw_ServiceStops e ON e.service_id=b.service_id AND b.seq_no<e.seq_no
    JOIN dbo.line l ON l.line_id=b.line_id
    CROSS APPLY dbo.fn_GetAvailability(b.service_id,b.seq_no,e.seq_no) a
    WHERE b.station_id=@from_station_id AND e.station_id=@to_station_id
      AND CONVERT(date,b.stop_at)=@depart_date
      AND b.status IN (N'待发车',N'已发车') AND b.stop_at>SYSDATETIME()
    ORDER BY b.stop_at;
END
GO


/* 7) 班次区段占用明细（调试与性能测试用，直接看"哪一段满、哪一段空"） */
CREATE OR ALTER PROCEDURE dbo.sp_ShowSegmentOccupancy
    @service_id INT
AS
BEGIN
    SET NOCOUNT ON;

    SELECT  o.segment_no,
            a.station_name AS from_station,
            b.station_name AS to_station,
            o.occupied_count,
            v.seat_capacity AS total_seats,
            v.seat_capacity - o.occupied_count AS remaining
      FROM  dbo.segment_occupancy AS o
      JOIN dbo.service s ON s.service_id=o.service_id
      JOIN dbo.vehicle v ON v.vehicle_id=s.vehicle_id
      JOIN  dbo.line_station      AS s1 ON s1.line_id = s.line_id AND s1.seq_no = o.segment_no
      JOIN  dbo.line_station      AS s2 ON s2.line_id = s.line_id AND s2.seq_no = o.segment_no + 1
      JOIN dbo.station a ON a.station_id=s1.station_id
      JOIN dbo.station b ON b.station_id=s2.station_id
     WHERE  o.service_id = @service_id
     ORDER BY o.segment_no;
END
GO

PRINT N'函数与查询类存储过程创建完成（3 个函数、6 个存储过程）。';
GO
