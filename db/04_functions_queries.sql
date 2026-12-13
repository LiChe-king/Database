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
     ORDER BY valid_from DESC, fare_rule_id DESC;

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
   混排班次末三分之一为硬卧，沿用简化座号，不模拟铺位层级。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_GenServiceSeats
    @service_id   INT,
    @seat_type_id INT,
    @mixed BIT = 0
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
        VALUES (@service_id, @seat_no, IIF(@mixed=1 AND @i > @total-@total/3, 4, @seat_type_id));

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
    @service_id   INT OUTPUT,
    @mixed BIT = 0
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
    DECLARE @mode nvarchar(20);
    SELECT @cap=v.seat_capacity, @line_code=l.line_code, @mode=l.transport_mode
    FROM dbo.line l JOIN dbo.vehicle v ON v.transport_mode=l.transport_mode
    WHERE l.line_id=@line_id AND v.vehicle_id=@vehicle_id AND l.is_active=1 AND v.is_active=1;
    IF @cap IS NULL THROW 50100,N'请选择同一运输方式的有效线路和车辆。',1;
    IF NOT EXISTS (SELECT 1 FROM dbo.seat_type WHERE seat_type_id=@seat_type_id)
       OR (@mode=N'公路' AND @seat_type_id<>1)
       OR (@mode=N'铁路' AND @seat_type_id=1)
       OR (@mixed=1 AND (@seat_type_id<>2 OR @cap<3))
        THROW 50117,N'公路限普通座，铁路请选择铁路席别，混排需至少三个席位。',1;

    SET XACT_ABORT ON;
    BEGIN TRAN;
    SET @hhmm = REPLACE(LEFT(CONVERT(VARCHAR(8), @depart_time, 108), 5), ':', '');
    SET @code = CONVERT(VARCHAR(8), @depart_date, 112) + '-' + @line_code + '-' + @hhmm;

    INSERT INTO dbo.service (service_code, line_id, vehicle_id, depart_date, depart_time, status)
    VALUES (@code, @line_id, @vehicle_id, @depart_date, @depart_time, N'待发车');

    SET @service_id = CAST(SCOPE_IDENTITY() AS INT);

    EXEC dbo.sp_GenServiceSeats @service_id = @service_id, @seat_type_id = @seat_type_id, @mixed = @mixed;
    COMMIT;
END
GO


/* ============================================================================
   三、查询类存储过程
   ============================================================================ */

-- 仅初始化和升级时执行。只迁移仍沿用原始汽车站序、没有班次的演示铁路线路。
CREATE OR ALTER PROCEDURE dbo.sp_PrepareDemoRail
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    DECLARE @routes TABLE(line_id int PRIMARY KEY);
    INSERT @routes
    SELECT l.line_id FROM dbo.line l
    JOIN dbo.station a ON l.start_station_id=a.station_id
    JOIN dbo.station b ON l.end_station_id=b.station_id
    WHERE l.line_id BETWEEN 36 AND 50 AND l.transport_mode=N'铁路'
      AND l.line_code=CONCAT('TL',RIGHT(CONCAT('0',l.line_id-35),2))
      AND l.line_name=CONCAT(a.station_name,N'—',b.station_name)
      AND l.start_station_id=l.line_id AND l.end_station_id=(l.line_id+4)%52+1
      AND NOT EXISTS (SELECT 1 FROM dbo.service WITH (UPDLOCK,HOLDLOCK) WHERE line_id=l.line_id)
      AND (SELECT COUNT(*) FROM dbo.line_station x WHERE x.line_id=l.line_id)=6
      AND NOT EXISTS (SELECT 1 FROM dbo.line_station x WHERE x.line_id=l.line_id
          AND (x.seq_no>6 OR x.station_id<>(l.line_id+x.seq_no-2)%52+1));
    IF EXISTS (SELECT 1 FROM @routes)
    BEGIN
        DECLARE @rail TABLE(pos int PRIMARY KEY, name nvarchar(50), city nvarchar(50));
        INSERT @rail VALUES
            (1,N'南宁东站',N'南宁'),(2,N'宾阳站',N'南宁'),(3,N'柳州站',N'柳州'),
            (4,N'鹿寨北站',N'柳州'),(5,N'永福南站',N'桂林'),(6,N'桂林北站',N'桂林'),
            (7,N'兴安北站',N'桂林'),(8,N'全州南站',N'桂林'),(9,N'东安东站',N'永州'),
            (10,N'永州站',N'永州'),(11,N'祁阳站',N'永州'),(12,N'祁东站',N'衡阳'),
            (13,N'衡阳东站',N'衡阳'),(14,N'衡山西站',N'衡阳'),(15,N'株洲西站',N'株洲'),
            (16,N'长沙南站',N'长沙'),(17,N'汨罗东站',N'岳阳'),(18,N'岳阳东站',N'岳阳'),
            (19,N'咸宁北站',N'咸宁'),(20,N'武汉站',N'武汉');
        INSERT dbo.station(station_name,city,station_grade)
        SELECT name,city,N'一级' FROM @rail r
        WHERE NOT EXISTS (SELECT 1 FROM dbo.station WHERE station_name=r.name);
        UPDATE x SET station_id=s.station_id
        FROM dbo.line_station x JOIN @routes l ON x.line_id=l.line_id
        JOIN @rail r ON r.pos=x.line_id-36+x.seq_no JOIN dbo.station s ON s.station_name=r.name;
        UPDATE l SET start_station_id=a.station_id,end_station_id=b.station_id,
                     line_name=CONCAT(a.station_name,N'—',b.station_name)
        FROM dbo.line l JOIN @routes x ON x.line_id=l.line_id
        JOIN @rail r ON r.pos=l.line_id-35 JOIN dbo.station a ON a.station_name=r.name
        JOIN @rail z ON z.pos=r.pos+5 JOIN dbo.station b ON b.station_name=z.name;

        -- 仅为新迁移的演示线路提供可调区间，保留所有历史规则。
        INSERT dbo.fare_rule(line_id,seat_type_id,from_seq,to_seq,fare,remark)
        SELECT l.line_id,t.id,p.a,p.b,dbo.fn_CalcFare(l.line_id,p.a,p.b,t.id,1,GETDATE()),N'铁路演示区间价'
        FROM @routes l CROSS JOIN (VALUES(2),(4)) t(id) CROSS JOIN (VALUES(1,6),(2,5),(1,5)) p(a,b)
        WHERE l.line_id<=40 AND NOT EXISTS (SELECT 1 FROM dbo.fare_rule f
            WHERE f.line_id=l.line_id AND f.seat_type_id=t.id AND f.from_seq=p.a AND f.to_seq=p.b);
    END;
    COMMIT;
END;
GO

/* 启动和跨日共用种子排班规则。已有排班的线路日期（含停班、改点）保持原样。 */
CREATE OR ALTER PROCEDURE dbo.sp_FillDemoServices
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @today date=CONVERT(date,GETDATE()),@day date,@line int,@id int,@clock time(0),
            @vehicle int,@seat int,@mixed bit;
    BEGIN TRAN;
    DECLARE slots CURSOR LOCAL STATIC READ_ONLY FOR
        SELECT d.travel_day,l.line_id,h.clock,v.vehicle_id,
               IIF(l.transport_mode=N'铁路',2,1),IIF(l.transport_mode=N'铁路',1,0)
        FROM dbo.line l JOIN dbo.vehicle v
          ON v.vehicle_id=IIF(l.transport_mode=N'铁路',l.line_id+10,l.line_id)
         AND v.transport_mode=l.transport_mode
        CROSS JOIN (VALUES (1),(2),(3),(4),(5)) n(day_no)
        CROSS APPLY (SELECT DATEADD(day,n.day_no,@today)) d(travel_day)
        CROSS JOIN (VALUES (CAST('08:00' AS time)),(CAST('14:30' AS time))) h(clock)
        WHERE ((l.transport_mode=N'公路' AND l.line_code LIKE 'GL[0-9][0-9]' AND l.line_id BETWEEN 1 AND 10)
            OR (l.transport_mode=N'铁路' AND l.line_code LIKE 'TL0[1-5]' AND l.line_id BETWEEN 36 AND 40 AND n.day_no<=3))
          AND l.is_active=1 AND v.is_active=1
          AND NOT EXISTS (SELECT 1 FROM dbo.service s WITH (UPDLOCK,HOLDLOCK)
              WHERE s.depart_date=d.travel_day AND
                    (s.line_id=l.line_id OR (s.vehicle_id=v.vehicle_id AND s.depart_time=h.clock)))
        ORDER BY IIF(l.transport_mode=N'铁路',1,0),d.travel_day,l.line_id,h.clock;
    OPEN slots;
    FETCH NEXT FROM slots INTO @day,@line,@clock,@vehicle,@seat,@mixed;
    WHILE @@FETCH_STATUS=0
    BEGIN
        EXEC dbo.sp_CreateService @line,@vehicle,@day,@clock,@seat,@id OUTPUT,@mixed;
        FETCH NEXT FROM slots INTO @day,@line,@clock,@vehicle,@seat,@mixed;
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
    @prefer     NVARCHAR(10) = N'无',
    @seat_type_id INT = NULL
AS
BEGIN
    SET NOCOUNT ON;

    SELECT  ss.seat_id,
            ss.seat_no,
            ss.seat_type_id, ss.is_window,
            ss.is_aisle
      FROM  dbo.fn_AvailableSeats(@service_id,@from_seq,@to_seq) AS ss
     WHERE (@seat_type_id IS NULL OR ss.seat_type_id=@seat_type_id)
       AND EXISTS (SELECT 1 FROM dbo.vw_ServiceStops WHERE service_id=@service_id
                   AND seq_no=@from_seq AND status IN (N'待发车',N'已发车') AND stop_at>SYSDATETIME())
     ORDER BY CASE WHEN @prefer = N'靠窗' AND ss.is_window = 1 THEN 0
                   WHEN @prefer = N'过道' AND ss.is_aisle  = 1 THEN 0
                   ELSE 1 END,
              ss.seat_id;
END
GO


-- 从全部席位出发，售罄的席别也保留一行。余票按整段空闲的固定座位统计。
CREATE OR ALTER FUNCTION dbo.fn_ClassAvailability(@service int,@origin int,@dest int)
RETURNS TABLE
AS RETURN (
    SELECT s.seat_type_id,t.type_name AS seat_type,COUNT(*) AS total_seats,COUNT(a.seat_id) AS remaining
    FROM dbo.service_seat s JOIN dbo.seat_type t ON t.seat_type_id=s.seat_type_id
    LEFT JOIN dbo.fn_AvailableSeats(@service,@origin,@dest) a ON a.seat_id=s.seat_id
    WHERE s.service_id=@service
    GROUP BY s.seat_type_id,t.type_name
);
GO

/* 6) 时刻表每班每席别一行。按上车站日期查询及计价。 */
CREATE OR ALTER PROCEDURE dbo.sp_QueryTimetable
    @from_station_id INT,
    @to_station_id INT,
    @depart_date DATE,
    @mode nvarchar(20)=NULL
AS
BEGIN
    SET NOCOUNT ON;
    SELECT b.service_id,b.service_code,l.line_code,l.line_name,l.transport_mode,
           b.stop_at AS board_at,e.stop_at AS arrive_at,
           b.seq_no AS from_seq,e.seq_no AS to_seq,
           dbo.fn_CalcFare(b.line_id,b.seq_no,e.seq_no,a.seat_type_id,1,@depart_date) AS adult_fare,
           a.seat_type_id,a.seat_type,a.remaining,a.total_seats,
           e.distance_from_start-b.distance_from_start AS distance
    FROM dbo.vw_ServiceStops b
    JOIN dbo.vw_ServiceStops e ON e.service_id=b.service_id AND b.seq_no<e.seq_no
    JOIN dbo.line l ON l.line_id=b.line_id
    CROSS APPLY dbo.fn_ClassAvailability(b.service_id,b.seq_no,e.seq_no) a
    WHERE b.station_id=@from_station_id AND e.station_id=@to_station_id
      AND (@mode IS NULL OR l.transport_mode=@mode)
      AND CONVERT(date,b.stop_at)=@depart_date
      AND b.status IN (N'待发车',N'已发车') AND b.stop_at>SYSDATETIME()
    ORDER BY b.stop_at,b.service_id,a.seat_type_id;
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

PRINT N'函数与查询类存储过程创建完成（4 个函数、7 个存储过程）。';
GO
