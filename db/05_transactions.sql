/* ============================================================================
   车站售票管理系统 —— 数据库结构脚本（第 5 部分：事务型存储过程）
   对应报告：5.3 物理结构优化（事务设计）、5.4 数据库实施
   ----------------------------------------------------------------------------
   统一事务模式（所有存储过程遵循同一模板）：
       DECLARE @own BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
       BEGIN TRY
           IF @own = 1 BEGIN TRAN;
           ...业务...
           IF @own = 1 COMMIT;
       END TRY
       BEGIN CATCH
           IF @@TRANCOUNT > 0 AND @own = 1 ROLLBACK;
           THROW;
       END CATCH
   这样同一过程既能单独调用（自己开事务），也能被上层过程嵌套调用（复用外层事务）。
   ============================================================================ */

USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO

-- 在线升级和新建库共用此定义，原票无需占用额外的关系表。
IF COL_LENGTH('dbo.ticket', 'original_ticket_id') IS NULL
    ALTER TABLE dbo.ticket ADD original_ticket_id bigint NULL
        CONSTRAINT FK_ticket_original REFERENCES dbo.ticket(ticket_id);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id=OBJECT_ID('dbo.ticket') AND name='UX_ticket_original')
    CREATE UNIQUE INDEX UX_ticket_original ON dbo.ticket(original_ticket_id)
        WHERE original_ticket_id IS NOT NULL;
GO


/* ============================================================================
   一、订单
   ============================================================================ */

/* 1) 创建订单 */
CREATE OR ALTER PROCEDURE dbo.sp_CreateOrder
    @channel       NVARCHAR(10),
    @user_id       INT          = NULL,
    @order_type    NVARCHAR(10) = N'普通',
    @expire_minute INT          = 15,
    @order_id      BIGINT       OUTPUT,
    @order_no      VARCHAR(32)  OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @n BIGINT;

    IF @channel NOT IN (N'窗口', N'网站', N'自助机')
       THROW 50021, N'售票渠道非法。', 1;

    SET @n = NEXT VALUE FOR dbo.seq_order_no;
    SET @order_no = 'O' + RIGHT('0000000000' + CAST(@n AS VARCHAR(20)), 10);

    INSERT INTO dbo.ticket_order (order_no, user_id, channel, order_type,
                                  total_amount, pay_status, expire_at)
    VALUES (@order_no, @user_id, @channel, @order_type,
            0, N'待支付', DATEADD(MINUTE, @expire_minute, SYSDATETIME()));

    SET @order_id = CAST(SCOPE_IDENTITY() AS BIGINT);
END
GO


/* ============================================================================
   二、售票核心
   ============================================================================ */

/* 2) 向订单添加一张车票 —— 全系统最关键的过程
   ----------------------------------------------------------------------------
   八步：
     ① 锁班次行（UPDLOCK, HOLDLOCK），串行化同一班次的并发售票
     ② 校验班次状态与站序合法性
     ③ 按"区间不重叠"挑座位，并支持靠窗 / 过道偏好
     ④ 计算票价（里程 × 费率 × 座位类型系数 × 票种折扣，或特殊定价）
     ⑤ 生成票号并写入车票（此时触发器自动维护区段占用）
     ⑥ 累加订单金额
     ⑦ 提交（或交由外层事务提交）
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_AddTicket
    @order_id         BIGINT,
    @service_id       INT,
    @from_seq         INT,
    @to_seq           INT,
    @passenger_id     BIGINT,
    @ticket_type_id   INT,
    @prefer           NVARCHAR(10) = N'无',
    @free_child_count TINYINT      = 0,
    @ticket_id        BIGINT       OUTPUT,
    @ticket_no        VARCHAR(32)  OUTPUT,
    @fare             DECIMAL(8,2) OUTPUT,
    @seat_no          VARCHAR(10)  OUTPUT,
    @seat_type_id     INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @own          BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END,
            @line_id      INT,
            @depart_date  DATE,
            @svc_status   NVARCHAR(10),
            @station_cnt  INT,
            @n            BIGINT;

    BEGIN TRY
        IF @own = 1 BEGIN TRAN;

        /* ① 锁定班次行 */
        SELECT @line_id = line_id, @depart_date = depart_date, @svc_status = status
          FROM dbo.service WITH (UPDLOCK, HOLDLOCK)
         WHERE service_id = @service_id;

        IF @line_id IS NULL
            THROW 50031, N'班次不存在。', 1;

        SELECT @depart_date=CONVERT(date,stop_at)
        FROM dbo.vw_ServiceStops
        WHERE service_id=@service_id AND seq_no=@from_seq AND stop_at>SYSDATETIME();
        IF @@ROWCOUNT=0 OR @svc_status NOT IN (N'待发车',N'已发车')
            THROW 50032, N'班次不可售或已过本站乘车时间。', 1;

        IF NOT EXISTS (SELECT 1 FROM dbo.ticket_order WITH (UPDLOCK)
                        WHERE order_id = @order_id AND pay_status = N'待支付'
                          AND (expire_at IS NULL OR expire_at>SYSDATETIME()))
            THROW 50033, N'订单不存在或已不是待支付状态。', 1;

        /* ② 校验站序 */
        SELECT @station_cnt = COUNT(*) FROM dbo.line_station WHERE line_id = @line_id;

        IF @from_seq < 1 OR @to_seq > @station_cnt OR @from_seq >= @to_seq
            THROW 50034, N'上下车站序非法。', 1;

        /* ③ 已持有班次更新锁，从全程可用的座位中按偏好分配。 */
        IF @seat_type_id IS NULL AND EXISTS (
            SELECT 1 FROM dbo.service_seat WHERE service_id=@service_id
            HAVING MIN(seat_type_id)<>MAX(seat_type_id))
            THROW 50118,N'该班次有多个席别，请先选择席别。',1;
        SELECT TOP (1) @seat_no=ss.seat_no, @seat_type_id=ss.seat_type_id
          FROM dbo.fn_AvailableSeats(@service_id,@from_seq,@to_seq) ss
         WHERE (@seat_type_id IS NULL OR ss.seat_type_id=@seat_type_id)
         ORDER BY CASE WHEN @prefer = N'靠窗' AND ss.is_window = 1 THEN 0
                       WHEN @prefer = N'过道' AND ss.is_aisle  = 1 THEN 0
                       ELSE 1 END,
                  ss.seat_id;

        IF @@ROWCOUNT = 0
            THROW 50035, N'所选席别在该区间已无可用座位，请重新查询。', 1;

        IF NOT EXISTS (SELECT 1 FROM dbo.ticket_type WHERE ticket_type_id=@ticket_type_id AND needs_seat=1)
            THROW 50036,N'请选择占座票种。',1;
        IF @free_child_count>1 OR (@free_child_count>0 AND @ticket_type_id<>1)
            THROW 50037,N'限每张成人票携带一名免票儿童。',1;

        /* ④ 计算票价 */
        SET @fare = dbo.fn_CalcFare(@line_id, @from_seq, @to_seq,
                                    @seat_type_id, @ticket_type_id, @depart_date);

        /* ⑤ 生成票号并写入（触发器随即维护区段占用） */
        SET @n = NEXT VALUE FOR dbo.seq_ticket_no;
        SET @ticket_no = 'T' + RIGHT('0000000000' + CAST(@n AS VARCHAR(20)), 10);

        INSERT INTO dbo.ticket (ticket_no, order_id, service_id, seat_no, passenger_id,
                                from_seq, to_seq, ticket_type_id, fare, free_child_count, status)
        VALUES (@ticket_no, @order_id, @service_id, @seat_no, @passenger_id,
                @from_seq, @to_seq, @ticket_type_id, @fare, @free_child_count, N'已锁定');

        SET @ticket_id = CAST(SCOPE_IDENTITY() AS BIGINT);

        /* ⑥ 累加订单金额 */
        UPDATE dbo.ticket_order
           SET total_amount = total_amount + @fare
         WHERE order_id = @order_id;

        IF @own = 1 COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 AND @own = 1 ROLLBACK;
        THROW;
    END CATCH
END
GO


/* 3) 窗口一键售票（单票）：建单 + 出票，演示时最常用 */
CREATE OR ALTER PROCEDURE dbo.sp_SellTicket
    @service_id       INT,
    @from_seq         INT,
    @to_seq           INT,
    @passenger_id     BIGINT,
    @ticket_type_id   INT,
    @channel          NVARCHAR(10) = N'窗口',
    @user_id          INT          = NULL,
    @prefer           NVARCHAR(10) = N'无',
    @free_child_count TINYINT      = 0,
    @order_id         BIGINT       OUTPUT,
    @order_no         VARCHAR(32)  OUTPUT,
    @ticket_id        BIGINT       OUTPUT,
    @ticket_no        VARCHAR(32)  OUTPUT,
    @fare             DECIMAL(8,2) OUTPUT,
    @seat_no          VARCHAR(10)  OUTPUT,
    @seat_type_id     INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @own BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;

    BEGIN TRY
        IF @own = 1 BEGIN TRAN;

        EXEC dbo.sp_CreateOrder
             @channel    = @channel,
             @user_id    = @user_id,
             @order_type = N'普通',
             @order_id   = @order_id  OUTPUT,
             @order_no   = @order_no  OUTPUT;

        EXEC dbo.sp_AddTicket
             @order_id         = @order_id,
             @service_id       = @service_id,
             @from_seq         = @from_seq,
             @to_seq           = @to_seq,
             @passenger_id     = @passenger_id,
             @ticket_type_id   = @ticket_type_id,
             @prefer           = @prefer,
             @free_child_count = @free_child_count,
             @ticket_id        = @ticket_id  OUTPUT,
             @ticket_no        = @ticket_no  OUTPUT,
             @fare             = @fare       OUTPUT,
             @seat_no          = @seat_no    OUTPUT,
             @seat_type_id     = @seat_type_id;

        IF @own = 1 COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 AND @own = 1 ROLLBACK;
        THROW;
    END CATCH
END
GO


/* ============================================================================
   三、支付与超时释放
   ============================================================================ */

/* 4) 假支付：不接外部渠道，直接落一条成功流水并把车票置为已售 */
CREATE OR ALTER PROCEDURE dbo.sp_PayOrder
    @order_id   BIGINT,
    @pay_method NVARCHAR(10)     = N'模拟支付',
    @pay_amount DECIMAL(10,2)    OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @own     BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END,
            @status  NVARCHAR(10),
            @expire  DATETIME2(0),
            @total   DECIMAL(10,2),
            @order_no VARCHAR(32);

    BEGIN TRY
        IF @own = 1 BEGIN TRAN;

        SELECT @status = pay_status, @expire = expire_at,
               @total = total_amount, @order_no = order_no
          FROM dbo.ticket_order WITH (UPDLOCK, HOLDLOCK)
         WHERE order_id = @order_id;

        IF @status IS NULL
            THROW 50041, N'订单不存在。', 1;

        IF @status <> N'待支付'
            THROW 50042, N'订单当前状态不是待支付，不能支付。', 1;

        /* 支付优先于关单：临界点上若已过期，则拒绝支付并提示重新下单 */
        IF @expire IS NOT NULL AND @expire <= SYSDATETIME()
            THROW 50043, N'订单已超时，请重新下单。', 1;

        IF NOT EXISTS (SELECT 1 FROM dbo.ticket WHERE order_id=@order_id AND status=N'已锁定')
           OR EXISTS (SELECT 1 FROM dbo.ticket t
               JOIN dbo.vw_ServiceStops b ON b.service_id=t.service_id AND b.seq_no=t.from_seq
               WHERE t.order_id=@order_id AND (b.stop_at<=SYSDATETIME()
                    OR b.status NOT IN (N'待发车',N'已发车')))
            THROW 50044,N'订单没有可支付的车票或已过乘车时间。',1;

        INSERT INTO dbo.payment (order_id, pay_method, amount, pay_status, trade_no)
        VALUES (@order_id, @pay_method, @total, N'成功', 'SIM-' + @order_no);

        UPDATE dbo.ticket_order
           SET pay_status = N'已支付', paid_at = SYSDATETIME()
         WHERE order_id = @order_id;

        UPDATE dbo.ticket
           SET status = N'已售'
         WHERE order_id = @order_id AND status = N'已锁定';

        SET @pay_amount = @total;

        IF @own = 1 COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 AND @own = 1 ROLLBACK;
        THROW;
    END CATCH
END
GO


/* 5) 释放超时未支付订单
   ----------------------------------------------------------------------------
   这是"幂等关单"的实现：条件更新先抢占状态，@@ROWCOUNT 判定是否本线程抢到，
   多线程 / 多次调用都不会重复释放。
   注意它只负责回收"没人再访问"的僵尸订单；
   用户访问订单时的"惰性失效"由应用层在查询前先调用本过程完成，二者互为补充。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_ReleaseExpiredOrders
    @released INT = 0 OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    SET XACT_ABORT ON;
    DECLARE @own bit=IIF(@@TRANCOUNT=0,1,0);
    DECLARE @expired table(order_id bigint PRIMARY KEY);
    BEGIN TRY
    IF @own=1 BEGIN TRAN;
    DECLARE @now DATETIME2 = SYSDATETIME();

    UPDATE dbo.ticket_order
       SET pay_status   = N'已取消',
           cancelled_at = @now
    OUTPUT inserted.order_id INTO @expired
     WHERE pay_status = N'待支付'
       AND (expire_at <= @now OR EXISTS (
           SELECT 1 FROM dbo.ticket t JOIN dbo.vw_ServiceStops b
             ON b.service_id=t.service_id AND b.seq_no=t.from_seq
           WHERE t.order_id=ticket_order.order_id AND t.status=N'已锁定' AND b.stop_at<=@now));

    SET @released = @@ROWCOUNT;

    IF @released > 0
    BEGIN
        /* 车票置为已取消 → 触发器自动减记区段占用，座位回到可售 */
        UPDATE t
           SET t.status = N'已取消'
          FROM dbo.ticket AS t
          JOIN @expired o ON o.order_id=t.order_id
         WHERE t.status=N'已锁定';
    END
    IF @own=1 COMMIT;
    END TRY
    BEGIN CATCH
        IF @own=1 AND XACT_STATE()<>0 ROLLBACK;
        THROW;
    END CATCH
END
GO


/* ============================================================================
   四、退票与改签
   ============================================================================ */

/* 6) 退票
   ----------------------------------------------------------------------------
   费率规则来自公路客运实际业务：
       开车前 2 小时（含）以上退票，收取票面 10% 手续费；
       开车前 2 小时以内退票，收取 20%；
       开车后不予退票；已检票的车票不予退票（触发器另有兜底）。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_RefundTicket
    @ticket_id     BIGINT,
    @operator_id   INT           = NULL,
    @reason        NVARCHAR(100) = N'旅客退票',
    @refund_rate   DECIMAL(4,2)  OUTPUT,
    @refund_fee    DECIMAL(8,2)  OUTPUT,
    @refund_amount DECIMAL(8,2)  OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @own    BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END,
            @status NVARCHAR(10),
            @fare   DECIMAL(8,2),
            @depart DATETIME2(0),
            @now    datetime2,
            @order_id BIGINT;

    BEGIN TRY
        IF @own = 1 BEGIN TRAN;

        SELECT @status   = t.status,
               @fare     = t.fare,
               @order_id = t.order_id,
               @depart   = b.stop_at
          FROM dbo.ticket AS t WITH (UPDLOCK, HOLDLOCK)
          JOIN dbo.vw_ServiceStops b ON b.service_id=t.service_id AND b.seq_no=t.from_seq
         WHERE t.ticket_id = @ticket_id;

        IF @status IS NULL
            THROW 50051, N'车票不存在。', 1;

        IF @status = N'已检票'
            THROW 50052, N'该车票已检票，不能退票。', 1;

        IF @status <> N'已售'
            THROW 50053, N'只有已售出的车票才能退票。', 1;

        SET @now=SYSDATETIME();
        IF @now>=@depart
            THROW 50054, N'已过本站乘车时间，不予退票。', 1;

        SET @refund_rate = CASE WHEN DATEADD(hour,2,@now)<=@depart THEN 0.10 ELSE 0.20 END;
        SET @refund_fee    = ROUND(@fare * @refund_rate, 2);
        SET @refund_amount = @fare - @refund_fee;

        INSERT INTO dbo.refund (ticket_id, refund_rate, refund_fee, refund_amount, reason, operator_id)
        VALUES (@ticket_id, @refund_rate, @refund_fee, @refund_amount, @reason, @operator_id);

        /* 置为已退票 → 触发器释放区段占用 */
        UPDATE dbo.ticket SET status = N'已退票' WHERE ticket_id = @ticket_id;

        UPDATE dbo.ticket_order
           SET pay_status = CASE WHEN NOT EXISTS (SELECT 1 FROM dbo.ticket WHERE order_id=@order_id AND status IN (N'已售',N'已检票')) THEN N'已退款' ELSE pay_status END,
               total_amount = total_amount - @fare
         WHERE order_id = @order_id;

        IF @own = 1 COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 AND @own = 1 ROLLBACK;
        THROW;
    END CATCH
END
GO


/* 团体整单退款。先锁定订单和全部成员，校验通过后按票取整、汇总。 */
CREATE OR ALTER PROCEDURE dbo.sp_RefundGroupOrder
    @order_id bigint, @operator_id int, @reason nvarchar(100)=N'团体整单退票'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own bit=IIF(@@TRANCOUNT=0,1,0), @now datetime2, @count int;
    DECLARE @members table(ticket_id bigint PRIMARY KEY, status nvarchar(20),
                           fare decimal(8,2), board_at datetime2(0));
    BEGIN TRY
        IF @own=1 BEGIN TRAN;
        IF NOT EXISTS (SELECT 1 FROM dbo.ticket_order WITH (UPDLOCK,HOLDLOCK)
                       WHERE order_id=@order_id AND order_type=N'团体' AND pay_status=N'已支付')
            THROW 50055,N'仅已支付的团体订单支持整单退票。',1;

        INSERT @members
        SELECT t.ticket_id,t.status,t.fare,b.stop_at
        FROM dbo.ticket t WITH (UPDLOCK,HOLDLOCK)
        JOIN dbo.vw_ServiceStops b ON b.service_id=t.service_id AND b.seq_no=t.from_seq
        WHERE t.order_id=@order_id;
        SET @count=@@ROWCOUNT;
        SET @now=SYSDATETIME();
        IF @count<2 OR EXISTS (SELECT 1 FROM @members WHERE status<>N'已售' OR board_at<=@now)
            THROW 50056,N'整单退票要求所有成员均为已售且未到乘车时间，本次未退任何车票。',1;

        INSERT dbo.refund(ticket_id,refund_rate,refund_fee,refund_amount,reason,operator_id,refund_time)
        SELECT ticket_id,rate,fee,fare-fee,@reason,@operator_id,@now
        FROM @members
        CROSS APPLY (VALUES (CASE WHEN DATEADD(hour,2,@now)<=board_at THEN 0.10 ELSE 0.20 END)) r(rate)
        CROSS APPLY (VALUES (ROUND(fare*rate,2))) f(fee);

        UPDATE dbo.ticket SET status=N'已退票' WHERE order_id=@order_id;
        UPDATE dbo.ticket_order SET pay_status=N'已退款',total_amount=0 WHERE order_id=@order_id;
        IF @own=1 COMMIT;
        SELECT @count AS refunded,SUM(r.refund_fee) AS fee,SUM(r.refund_amount) AS net
        FROM dbo.refund r JOIN @members m ON m.ticket_id=r.ticket_id;
    END TRY
    BEGIN CATCH
        IF @own=1 AND XACT_STATE()<>0 ROLLBACK;
        THROW;
    END CATCH
END;
GO

/* 7) 改签
   ----------------------------------------------------------------------------
   实现为"退旧票 + 售新票"的复合事务，二者必须同时成功或同时失败。
   规则：开车前办理、限同线路、以一次为限（原票置为已改签，不可再次改签）。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_ChangeTicket
    @ticket_id      BIGINT,
    @new_service_id INT,
    @operator_id    INT           = NULL,
    @prefer         NVARCHAR(10)  = N'无',
    @new_ticket_id  BIGINT        OUTPUT,
    @new_ticket_no  VARCHAR(32)   OUTPUT,
    @new_seat_no    VARCHAR(10)   OUTPUT,
    @diff_amount    DECIMAL(8,2)  OUTPUT,
    @seat_type_id   INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @own        BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END,
            @status     NVARCHAR(10),
            @old_line   INT,
            @original   BIGINT,
            @old_number VARCHAR(32),
            @owner      INT,
            @channel    NVARCHAR(10),
            @old_fare   DECIMAL(8,2),
            @from_seq   INT,
            @to_seq     INT,
            @pass_id    BIGINT,
            @ttype      INT,
            @child      TINYINT,
            @order_id   BIGINT,
            @new_line   INT,
            @old_depart DATETIME2(0),
            @new_fare   DECIMAL(8,2),
            @new_order  BIGINT,
            @dummy_no   VARCHAR(32),
            @old_ord_no VARCHAR(32);

    BEGIN TRY
        IF @own = 1 BEGIN TRAN;

        SELECT @status   = t.status,
               @old_line = s.line_id,
               @original = t.original_ticket_id,
               @old_number = t.ticket_no,
               @owner = o.user_id,
               @old_fare = t.fare,
               @from_seq = t.from_seq,
               @to_seq   = t.to_seq,
               @pass_id  = t.passenger_id,
               @ttype    = t.ticket_type_id,
               @child    = t.free_child_count,
               @order_id = t.order_id,
               @old_ord_no = o.order_no,
               @channel = o.channel,
               @old_depart = s.stop_at
          FROM dbo.ticket AS t WITH (UPDLOCK, HOLDLOCK)
          JOIN dbo.vw_ServiceStops AS s ON s.service_id=t.service_id AND s.seq_no=t.from_seq
          JOIN dbo.ticket_order AS o ON o.order_id = t.order_id
         WHERE t.ticket_id = @ticket_id;

        IF @status IS NULL
            THROW 50061, N'车票不存在。', 1;

        IF @status = N'已检票'
            THROW 50062, N'该车票已检票，不能改签。', 1;

        IF @status <> N'已售'
            THROW 50063, N'只有已售出的车票才能改签。', 1;

        -- 同时识别旧版生成的改签订单。即使没有关联字段也不能重复改签。
        IF @original IS NOT NULL OR EXISTS (
            SELECT 1 FROM dbo.payment
            WHERE order_id=@order_id AND trade_no LIKE 'CHG-%' AND pay_status=N'成功'
        )
            THROW 50068, N'每张车票只允许改签一次，该票已办理过改签。', 1;

        IF SYSDATETIME() >= @old_depart
            THROW 50064, N'已过原票本站乘车时间，不能改签。', 1;

        SELECT @new_line = line_id
          FROM dbo.service WHERE service_id = @new_service_id;

        IF @new_line IS NULL
            THROW 50065, N'目标班次不存在。', 1;

        IF EXISTS(SELECT 1 FROM dbo.ticket WHERE ticket_id=@ticket_id AND service_id=@new_service_id)
            THROW 50067,N'请选择其他班次。',1;
        IF @new_line <> @old_line
            THROW 50066, N'改签仅限同一线路的班次。', 1;

        /* 售新票：内部复用 sp_AddTicket，事务由本过程统一控制 */
        EXEC dbo.sp_CreateOrder
             @channel    = @channel,
             @user_id    = @owner,
             @order_type = N'普通',
             @order_id   = @new_order  OUTPUT,
             @order_no   = @dummy_no   OUTPUT;

        EXEC dbo.sp_AddTicket
             @order_id         = @new_order,
             @service_id       = @new_service_id,
             @from_seq         = @from_seq,
             @to_seq           = @to_seq,
             @passenger_id     = @pass_id,
             @ticket_type_id   = @ttype,
             @prefer           = @prefer,
             @free_child_count = @child,
             @ticket_id        = @new_ticket_id  OUTPUT,
             @ticket_no        = @new_ticket_no  OUTPUT,
             @fare             = @new_fare       OUTPUT,
             @seat_no          = @new_seat_no    OUTPUT,
             @seat_type_id     = @seat_type_id;

        /* 保留原支付流水，新票按差额结算。负数代表退差额。 */
        SET @diff_amount = @new_fare - @old_fare;
        UPDATE dbo.ticket
           SET status = N'已售', original_ticket_id = @ticket_id
         WHERE ticket_id = @new_ticket_id;

        INSERT INTO dbo.payment (order_id, pay_method, amount, pay_status, trade_no)
        VALUES (@new_order, N'模拟支付', @diff_amount, N'成功', 'CHG-' + @dummy_no);

        UPDATE dbo.ticket_order
           SET pay_status = N'已支付', paid_at = SYSDATETIME()
         WHERE order_id = @new_order;

        /* 原票作废：置为已改签 → 触发器释放原区段占用 */
        UPDATE dbo.ticket SET status = N'已改签' WHERE ticket_id = @ticket_id;

        UPDATE dbo.ticket_order
           SET total_amount = total_amount - @old_fare,
               pay_status = CASE WHEN EXISTS (
                   SELECT 1 FROM dbo.ticket
                   WHERE order_id=@order_id AND status IN (N'已售',N'已检票')
               ) THEN N'已支付' ELSE N'已改签' END
         WHERE order_id = @order_id;

        INSERT INTO dbo.oplog (user_id, action, target, detail)
        VALUES (@operator_id, N'改签', @old_ord_no,
                CONCAT(N'原票 ', @old_number, N' → 新票 ', @new_ticket_no,
                       N'，新订单 ', @dummy_no, N'，差价 ', @diff_amount));

        IF @own = 1 COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 AND @own = 1 ROLLBACK;
        THROW;
    END CATCH
END
GO


/* ============================================================================
   五、站务
   ============================================================================ */

/* 8) 检票 */
CREATE OR ALTER PROCEDURE dbo.sp_CheckIn
    @ticket_no   VARCHAR(32),
    @gate_no     VARCHAR(10) = NULL,
    @operator_id INT         = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @own       BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END,
            @ticket_id BIGINT,
            @status    NVARCHAR(10);

    BEGIN TRY
        IF @own = 1 BEGIN TRAN;

        SELECT @ticket_id = ticket_id, @status = status
          FROM dbo.ticket WITH (UPDLOCK, HOLDLOCK)
         WHERE ticket_no = @ticket_no;

        IF @ticket_id IS NULL
            THROW 50071, N'车票不存在。', 1;

        IF @status = N'已检票'
            THROW 50072, N'该车票已检票，不能重复检票。', 1;

        IF @status <> N'已售'
            THROW 50073, N'只有已售出的车票才能检票。', 1;

        INSERT INTO dbo.checkin (ticket_id, gate_no, operator_id)
        VALUES (@ticket_id, @gate_no, @operator_id);

        UPDATE dbo.ticket
           SET status = N'已检票'
         WHERE ticket_id = @ticket_id;

        IF @own = 1 COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 AND @own = 1 ROLLBACK;
        THROW;
    END CATCH
END
GO


/* 9) 停班：状态置停班 + 生成通知 + 已售票全额退款
   ----------------------------------------------------------------------------
   停班属车站责任，退票不收取手续费（费率 0），与旅客主动退票区分开。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_StopService
    @service_id  INT,
    @reason      NVARCHAR(100) = N'班次停开',
    @operator_id INT           = NULL,
    @refund_cnt  INT           = 0 OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @own    BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END,
            @status NVARCHAR(10),
            @code   VARCHAR(30);

    BEGIN TRY
        IF @own = 1 BEGIN TRAN;

        SELECT @status = status, @code = service_code
          FROM dbo.service WITH (UPDLOCK, HOLDLOCK)
         WHERE service_id = @service_id;

        IF @status IS NULL
            THROW 50081, N'班次不存在。', 1;

        IF @status <> N'待发车' OR EXISTS (SELECT 1 FROM dbo.vw_ServiceStops
              WHERE service_id=@service_id AND seq_no=1 AND stop_at<=SYSDATETIME())
            THROW 50082, N'只有待发车的班次才能停班。', 1;

        UPDATE dbo.service SET status = N'已停班' WHERE service_id = @service_id;

        INSERT INTO dbo.service_notice (service_id, notice_type, old_value, new_value, content, created_by)
        VALUES (@service_id, N'停班', @status, N'已停班',
                N'班次 ' + @code + N' 已停开，原因：' + @reason, @operator_id);

        -- 未支付订单取消，整单释放座位，禁止停班后继续支付。
        UPDATE o SET pay_status=N'已取消',cancelled_at=SYSDATETIME()
          FROM dbo.ticket_order o WHERE pay_status=N'待支付' AND EXISTS
          (SELECT 1 FROM dbo.ticket t WHERE t.order_id=o.order_id AND t.service_id=@service_id);
        UPDATE t SET status=N'已取消' FROM dbo.ticket t JOIN dbo.ticket_order o ON o.order_id=t.order_id
          WHERE o.pay_status=N'已取消' AND t.status=N'已锁定';

        DECLARE @stopped TABLE (order_id bigint, fare decimal(8,2));
        /* 已售票全额退款（费率 0，不扣手续费） */
        INSERT INTO dbo.refund (ticket_id, refund_rate, refund_fee, refund_amount, reason, operator_id)
        SELECT t.ticket_id, 0, 0, t.fare, @reason, @operator_id
          FROM dbo.ticket AS t
         WHERE t.service_id = @service_id
           AND t.status     = N'已售';

        SET @refund_cnt = @@ROWCOUNT;

        UPDATE dbo.ticket
           SET status = N'已退票'
         OUTPUT inserted.order_id, inserted.fare INTO @stopped
         WHERE service_id = @service_id AND status = N'已售';

        UPDATE o SET total_amount=o.total_amount-r.amount,
               pay_status=CASE WHEN EXISTS (SELECT 1 FROM dbo.ticket live WHERE live.order_id=o.order_id
                 AND live.status IN (N'已售',N'已检票')) THEN o.pay_status ELSE N'已退款' END
          FROM dbo.ticket_order o
          JOIN (SELECT order_id,SUM(fare) AS amount FROM @stopped GROUP BY order_id) r ON r.order_id=o.order_id;

        IF @own = 1 COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 AND @own = 1 ROLLBACK;
        THROW;
    END CATCH
END
GO


/* ============================================================================
   六、数据一致性对账
   ============================================================================ */

/* 10) 校验"区段占用预计算表"与"车票事实"是否一致
   ----------------------------------------------------------------------------
   判断某个区段 segment_no 是否被某张票占用，无需展开区间，只用一句话：
       票的上车站序 <= 区段编号 < 票的下车站序
   这正是"半开区间包含"的定义，用来替代递归展开，代价极低。
   ---------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_CheckConsistency
AS
BEGIN
    SET NOCOUNT ON;

    SELECT  o.service_id,
            o.segment_no,
            o.occupied_count                                    AS stored_count,
            (SELECT COUNT(*)
               FROM dbo.ticket AS t
              WHERE t.service_id = o.service_id
                AND t.seat_no IS NOT NULL
                AND t.status IN (N'已锁定', N'已售', N'已检票')
                AND t.from_seq <= o.segment_no
                AND t.to_seq   >  o.segment_no)                 AS actual_count
      INTO  #diff
      FROM  dbo.segment_occupancy AS o;

    SELECT  service_id, segment_no, stored_count, actual_count,
            actual_count - stored_count AS diff
      FROM  #diff
     WHERE  stored_count <> actual_count
     ORDER BY service_id, segment_no;

    IF NOT EXISTS (SELECT 1 FROM #diff WHERE stored_count <> actual_count)
        PRINT N'一致性校验通过：区段占用与车票事实完全吻合。';
    ELSE
        PRINT N'警告：存在区段占用不一致的记录，见上方结果集。';

    DROP TABLE #diff;
END
GO

PRINT N'事务型存储过程创建完成（11 个）。';
GO
