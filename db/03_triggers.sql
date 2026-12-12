/* ============================================================================
   车站售票管理系统 —— 数据库结构脚本（第 3 部分：序列与触发器）
   对应报告：5.3 物理结构优化（触发器设计）、5.4 数据库实施
   ----------------------------------------------------------------------------
   各区段的占用人数用于统计客流和对账。
   预计算表 segment_occupancy，由触发器在车票状态变化时增量维护，
   再用 sp_CheckConsistency 定期对账，兼顾性能与正确性。
   ============================================================================ */

USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO

/* ----------------------------------------------------------------------------
   一、序列对象（用于生成票号、订单号）
   ---------------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.seq_ticket_no', N'SO') IS NULL
    CREATE SEQUENCE dbo.seq_ticket_no AS BIGINT START WITH 1 INCREMENT BY 1;
GO
IF OBJECT_ID(N'dbo.seq_order_no', N'SO') IS NULL
    CREATE SEQUENCE dbo.seq_order_no AS BIGINT START WITH 1 INCREMENT BY 1;
GO


/* ----------------------------------------------------------------------------
   二、触发器 1：车票插入时累加区段占用
   ----------------------------------------------------------------------------
   一张 A→D 的票（from_seq=1, to_seq=4）实际占用 3 个区段：
       [1,2) [2,3) [3,4)
   即 segment_no ∈ [from_seq, to_seq - 1]。
   仅"占用态"的车票计入：已锁定 / 已售 / 已检票。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER TRIGGER trg_ticket_Occupy_Insert
ON dbo.ticket AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;

    CREATE TABLE #ticket_delta (
        service_id INT     NOT NULL,
        segment_no INT     NOT NULL,
        cnt        INT     NOT NULL
    );

    /* 递归展开每张票覆盖的区段 */
    ;WITH src AS (
        SELECT service_id, from_seq, to_seq
          FROM inserted
         WHERE seat_no IS NOT NULL
           AND status IN (N'已锁定', N'已售', N'已检票')
    ),
    seg AS (
        SELECT service_id, from_seq AS segment_no, to_seq FROM src
        UNION ALL
        SELECT service_id, segment_no + 1, to_seq
          FROM seg
         WHERE segment_no + 1 < to_seq
    )
    INSERT INTO #ticket_delta (service_id, segment_no, cnt)
    SELECT service_id, segment_no, COUNT(*)
      FROM seg
     GROUP BY service_id, segment_no
    OPTION (MAXRECURSION 200);

    /* 已有区段行：累加 */
    UPDATE so
       SET so.occupied_count = so.occupied_count + d.cnt
      FROM dbo.segment_occupancy AS so
      JOIN #ticket_delta AS d
        ON d.service_id = so.service_id
       AND d.segment_no = so.segment_no;

    /* 缺失的区段行：补插（防御性处理，正常情况下班次创建时已预置） */
    INSERT INTO dbo.segment_occupancy (service_id, segment_no, occupied_count)
    SELECT d.service_id, d.segment_no, d.cnt
      FROM #ticket_delta AS d
     WHERE d.cnt > 0
       AND NOT EXISTS (SELECT 1 FROM dbo.segment_occupancy AS so
                        WHERE so.service_id = d.service_id
                          AND so.segment_no = d.segment_no);

    DROP TABLE #ticket_delta;
END
GO


/* ----------------------------------------------------------------------------
   三、触发器 2：车票更新时调整区段占用
   ----------------------------------------------------------------------------
   以"旧值 −1 / 新值 +1"的方式求净变化量。
   售出（已锁定→已售）、退票（已售→已退票）、检票（已售→已检票）、
   改签（已售→已改签）、超时取消（已锁定→已取消）都会触发本触发器。
   之所以不怕"无变化"的更新：净变化量为 0，UPDATE 只是写回原值。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER TRIGGER trg_ticket_Occupy_Update
ON dbo.ticket AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;

    CREATE TABLE #ticket_delta (
        service_id INT NOT NULL,
        segment_no INT NOT NULL,
        cnt        INT NOT NULL
    );

    /* 旧值：若原为占用态，则释放 */
    ;WITH src AS (
        SELECT service_id, from_seq, to_seq
          FROM deleted
         WHERE seat_no IS NOT NULL
           AND status IN (N'已锁定', N'已售', N'已检票')
    ),
    seg AS (
        SELECT service_id, from_seq AS segment_no, to_seq FROM src
        UNION ALL
        SELECT service_id, segment_no + 1, to_seq
          FROM seg
         WHERE segment_no + 1 < to_seq
    )
    INSERT INTO #ticket_delta (service_id, segment_no, cnt)
    SELECT service_id, segment_no, -COUNT(*)
      FROM seg
     GROUP BY service_id, segment_no
    OPTION (MAXRECURSION 200);

    /* 新值：若现为占用态，则占用 */
    ;WITH src AS (
        SELECT service_id, from_seq, to_seq
          FROM inserted
         WHERE seat_no IS NOT NULL
           AND status IN (N'已锁定', N'已售', N'已检票')
    ),
    seg AS (
        SELECT service_id, from_seq AS segment_no, to_seq FROM src
        UNION ALL
        SELECT service_id, segment_no + 1, to_seq
          FROM seg
         WHERE segment_no + 1 < to_seq
    )
    INSERT INTO #ticket_delta (service_id, segment_no, cnt)
    SELECT service_id, segment_no, COUNT(*)
      FROM seg
     GROUP BY service_id, segment_no
    OPTION (MAXRECURSION 200);

    /* 净变化量汇总 */
    UPDATE so
       SET so.occupied_count = so.occupied_count + d.cnt
      FROM dbo.segment_occupancy AS so
      JOIN (SELECT service_id, segment_no, SUM(cnt) AS cnt
              FROM #ticket_delta
             GROUP BY service_id, segment_no) AS d
        ON d.service_id = so.service_id
       AND d.segment_no = so.segment_no;

    INSERT INTO dbo.segment_occupancy (service_id, segment_no, occupied_count)
    SELECT d.service_id, d.segment_no, d.cnt
      FROM (SELECT service_id, segment_no, SUM(cnt) AS cnt
              FROM #ticket_delta
             GROUP BY service_id, segment_no) AS d
     WHERE d.cnt > 0
       AND NOT EXISTS (SELECT 1 FROM dbo.segment_occupancy AS so
                        WHERE so.service_id = d.service_id
                          AND so.segment_no = d.segment_no);

    DROP TABLE #ticket_delta;
END
GO


/* ----------------------------------------------------------------------------
   四、触发器 3：车票删除时减记区段占用
   ---------------------------------------------------------------------------- */
CREATE OR ALTER TRIGGER trg_ticket_Occupy_Delete
ON dbo.ticket AFTER DELETE
AS
BEGIN
    SET NOCOUNT ON;

    ;WITH src AS (
        SELECT service_id, from_seq, to_seq
          FROM deleted
         WHERE seat_no IS NOT NULL
           AND status IN (N'已锁定', N'已售', N'已检票')
    ),
    seg AS (
        SELECT service_id, from_seq AS segment_no, to_seq FROM src
        UNION ALL
        SELECT service_id, segment_no + 1, to_seq
          FROM seg
         WHERE segment_no + 1 < to_seq
    ),
    delta AS (
        SELECT service_id, segment_no, COUNT(*) AS cnt
          FROM seg
         GROUP BY service_id, segment_no
    )
    UPDATE so
       SET so.occupied_count = so.occupied_count - d.cnt
      FROM dbo.segment_occupancy AS so
      JOIN delta AS d
        ON d.service_id = so.service_id
       AND d.segment_no = so.segment_no
    OPTION (MAXRECURSION 200);
END
GO


/* ----------------------------------------------------------------------------
   五、触发器 4：区间重叠校验（数据库层的最后防线）
   ----------------------------------------------------------------------------
   唯一约束 UQ_seat_no 只能防止"同一座位被插两次"，
   却防不住"同一座位的两个重叠区间"——这是 CHECK 约束表达不了的用户定义完整性。
   存储过程里已有判断，此处再设一道防线，任何绕过存储过程的直接 INSERT 都会被拒绝。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER TRIGGER trg_ticket_CheckOverlap
ON dbo.ticket AFTER INSERT, UPDATE
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM inserted) RETURN;

    IF EXISTS (
        SELECT 1
          FROM inserted AS i
          JOIN dbo.ticket AS t
            ON t.service_id = i.service_id
           AND t.seat_no    = i.seat_no
           AND t.ticket_id <> i.ticket_id
         WHERE i.seat_no IS NOT NULL
           AND i.status IN (N'已锁定', N'已售', N'已检票')
           AND t.status IN (N'已锁定', N'已售', N'已检票')
           AND t.from_seq < i.to_seq          -- 区间 [t.from, t.to) 与 [i.from, i.to) 重叠
           AND t.to_seq   > i.from_seq
    )
    BEGIN
        RAISERROR (N'座位区间冲突：该座位在所选区间内已被占用。', 16, 1);
        ROLLBACK TRANSACTION;
    END
END
GO


/* ----------------------------------------------------------------------------
   六、触发器 5：检票即锁死退票（业务规则下沉到数据库）
   ----------------------------------------------------------------------------
   已检票的车票不允许再改为"已退票"，防止应用层漏判。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER TRIGGER trg_ticket_NoRefundAfterCheckin
ON dbo.ticket AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;

    IF EXISTS (
        SELECT 1
          FROM inserted AS i
          JOIN deleted  AS d ON d.ticket_id = i.ticket_id
         WHERE d.status = N'已检票'
           AND i.status = N'已退票'
    )
    BEGIN
        RAISERROR (N'该车票已检票，不允许退票。', 16, 1);
        ROLLBACK TRANSACTION;
    END
END
GO

PRINT N'序列与触发器创建完成（5 个触发器）。';
GO
