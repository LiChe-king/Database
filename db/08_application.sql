USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO
-- 升级上一版数据库，仅迁移旧的检票员映射，后续角色修改以管理员设置为准。
IF NOT EXISTS (SELECT 1 FROM dbo.business_code WHERE category='role' AND role_code='GATE')
BEGIN
    INSERT dbo.business_code(category,item_id,item_name,role_code,description)
    VALUES ('role',5,N'检票员','GATE',N'检票及查看检票人数');
    UPDATE dbo.sys_user SET role_id=5 WHERE role_id=2 AND window_no LIKE 'GATE%';
END;
IF NOT EXISTS (SELECT 1 FROM dbo.business_code WHERE category='order_status' AND item_name=N'已改签')
    INSERT dbo.business_code(category,item_id,item_name) VALUES ('order_status',5,N'已改签');
GO

-- 认证仅返回登录身份，不向应用返回口令散列。
CREATE OR ALTER PROCEDURE dbo.sp_LoginStaff @login varchar(20), @hash varchar(64)
AS
SELECT u.user_id, u.user_name, u.window_no, r.role_code, r.role_name
FROM dbo.sys_user u JOIN dbo.sys_role r ON u.role_id=r.role_id
WHERE u.login_name=@login AND u.pwd_hash=@hash AND u.is_active=1;
GO
-- 每次进入员工页面重新核验当前角色，停用或调岗后旧会话立即失效。
CREATE OR ALTER PROCEDURE dbo.sp_CurrentStaff @uid int
AS
SELECT u.user_name, u.window_no, r.role_code, r.role_name
FROM dbo.sys_user u JOIN dbo.sys_role r ON u.role_id=r.role_id
WHERE u.user_id=@uid AND u.is_active=1;
GO

CREATE OR ALTER PROCEDURE dbo.sp_FindPassenger @card varchar(18)
AS
SELECT passenger_id, passenger_name FROM dbo.passenger WHERE id_card=@card;
GO
CREATE OR ALTER VIEW dbo.vw_BookingStations AS
SELECT DISTINCT s.station_id,s.station_name,l.transport_mode
FROM dbo.station s JOIN dbo.line_station x ON x.station_id=s.station_id
JOIN dbo.line l ON l.line_id=x.line_id WHERE s.is_active=1 AND l.is_active=1;
GO
CREATE OR ALTER VIEW dbo.vw_BookingOptions AS
SELECT category, item_id, item_name FROM dbo.business_code
WHERE category IN ('preference','payment_method');
GO
CREATE OR ALTER VIEW dbo.vw_BookingTypes AS
SELECT ticket_type_id, type_name FROM dbo.ticket_type WHERE needs_seat=1;
GO
CREATE OR ALTER VIEW dbo.vw_FareRules AS
SELECT f.fare_rule_id, l.transport_mode, l.line_name, a.station_name AS origin, b.station_name AS destination,
       t.type_name, f.fare, f.valid_from, f.valid_to
FROM dbo.fare_rule f JOIN dbo.line l ON l.line_id=f.line_id
JOIN dbo.seat_type t ON t.seat_type_id=f.seat_type_id
JOIN dbo.line_station x ON x.line_id=f.line_id AND x.seq_no=f.from_seq
JOIN dbo.line_station y ON y.line_id=f.line_id AND y.seq_no=f.to_seq
JOIN dbo.station a ON a.station_id=x.station_id JOIN dbo.station b ON b.station_id=y.station_id
WHERE (l.transport_mode=N'公路' AND f.seat_type_id=1) OR (l.transport_mode=N'铁路' AND f.seat_type_id<>1);
GO
CREATE OR ALTER PROCEDURE dbo.sp_AdjustFare @rule int, @fare decimal(8,2)
AS
BEGIN
    SET NOCOUNT ON;
    IF @fare < 0 THROW 50091,N'票价不能小于零。',1;
    UPDATE dbo.fare_rule SET fare=@fare WHERE fare_rule_id=@rule;
    IF @@ROWCOUNT=0 THROW 50092,N'票价规则不存在。',1;
END;
GO
-- 同线路改签后仅新票有效，已退票只保留手续费。
CREATE OR ALTER VIEW dbo.vw_LineRevenue AS
SELECT l.line_name, SUM(CASE WHEN t.status IN (N'已售',N'已检票') THEN t.fare
                             WHEN t.status=N'已退票' THEN r.refund_fee ELSE 0 END) AS revenue
FROM dbo.line l LEFT JOIN dbo.service s ON s.line_id=l.line_id
LEFT JOIN dbo.ticket t ON t.service_id=s.service_id
LEFT JOIN dbo.refund r ON r.ticket_id=t.ticket_id
GROUP BY l.line_id,l.line_name;
GO

CREATE OR ALTER PROCEDURE dbo.sp_IdentifyPassenger @card varchar(18), @phone varchar(20)
AS
SELECT passenger_id, passenger_name FROM dbo.passenger WHERE id_card=@card AND phone=@phone;
GO
-- 售后窗口只接触办理业务所需字段，不向其开放证件号、电话等整表资料。
CREATE OR ALTER VIEW dbo.vw_AfterSales AS
SELECT d.ticket_id, d.ticket_no, d.order_id, d.order_no, d.order_type,
       d.passenger_name, d.service_id, d.line_id, d.line_name, d.from_seq, d.to_seq, t.ticket_type_id, d.seat_type, d.service_code,
       d.from_station, d.to_station, d.board_at, d.seat_no, d.fare, d.status,
       old.ticket_no AS original_no, replacement.ticket_no AS replacement_no,
       IIF(d.board_at>SYSDATETIME(),1,0) AS before_boarding
FROM dbo.vw_TicketDetail d
JOIN dbo.ticket t ON t.ticket_id=d.ticket_id
LEFT JOIN dbo.ticket old ON old.ticket_id=t.original_ticket_id
LEFT JOIN dbo.ticket replacement ON replacement.original_ticket_id=t.ticket_id;
GO

-- 只读会话身份由应用在降权前设置。个人订单不可由请求参数指定他人身份。
CREATE OR ALTER VIEW dbo.vw_MyTickets AS
SELECT d.ticket_id, d.ticket_no, d.order_no, d.passenger_name,
       d.from_station, d.to_station, d.line_name, d.service_code,
       d.board_at, d.arrive_at, d.distance, d.seat_no, d.seat_type, d.ticket_type,
       d.free_child_count, d.fare, d.status, d.pay_status, o.order_id,
       o.total_amount, o.channel, old.ticket_no AS original_no,
       replacement.ticket_no AS replacement_no,
       COALESCE(t.fare-old.fare, replacement.fare-t.fare) AS change_difference,
       (SELECT MIN(deadline) FROM (VALUES (o.expire_at),(d.board_at)) times(deadline)) AS expire_at
FROM dbo.vw_TicketDetail d
JOIN dbo.ticket t ON d.ticket_id=t.ticket_id
JOIN dbo.ticket_order o ON o.order_id=t.order_id
LEFT JOIN dbo.ticket old ON old.ticket_id=t.original_ticket_id
LEFT JOIN dbo.ticket replacement ON replacement.original_ticket_id=t.ticket_id
WHERE (USER_NAME()=N'u_passenger' AND o.channel=N'网站'
       AND t.passenger_id=CONVERT(bigint, SESSION_CONTEXT(N'actor')))
   OR (USER_NAME()=N'u_clerk' AND o.user_id=CONVERT(int, SESSION_CONTEXT(N'actor')));
GO

CREATE OR ALTER PROCEDURE dbo.sp_OpenTicket @ticket varchar(32)
AS
SELECT * FROM dbo.vw_MyTickets WHERE ticket_no=@ticket;
GO

CREATE OR ALTER PROCEDURE dbo.sp_OrderHistory
AS
SELECT order_no, ticket_no, service_code, from_station, to_station, board_at,
       arrive_at, seat_type, seat_no, fare, pay_status, status, original_no, replacement_no
FROM dbo.vw_MyTickets
ORDER BY ticket_id DESC;
GO

-- 乘客身份、售票员和渠道由当前数据库用户确定。底层建单和收款过程不直接授权。
CREATE OR ALTER PROCEDURE dbo.sp_BookForSession
    @service int, @origin int, @dest int, @passenger bigint, @kind int,
    @prefer nvarchar(10), @children tinyint,@seat_type_id int=NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @actor bigint=CONVERT(bigint, SESSION_CONTEXT(N'actor')),
            @clerk int, @channel nvarchar(10), @order bigint, @number varchar(32),
            @ticket bigint, @ticket_no varchar(32), @fare decimal(8,2), @seat varchar(10);
    IF @actor IS NULL THROW 50110,N'请先登录。',1;
    IF USER_NAME()=N'u_passenger'
    BEGIN
        SET @passenger=@actor;
        SET @channel=N'网站';
    END
    ELSE IF USER_NAME()=N'u_clerk'
    BEGIN
        SET @clerk=@actor;
        SET @channel=N'窗口';
    END
    ELSE THROW 50111,N'当前身份不能售票。',1;

    EXEC dbo.sp_SellTicket @service,@origin,@dest,@passenger,@kind,@channel,@clerk,@prefer,@children,
         @order OUTPUT,@number OUTPUT,@ticket OUTPUT,@ticket_no OUTPUT,@fare OUTPUT,@seat OUTPUT,@seat_type_id;
    SELECT @ticket_no AS ticket_no;
END;
GO

CREATE OR ALTER PROCEDURE dbo.sp_PayForSession @order_id bigint, @method nvarchar(10)
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM dbo.vw_MyTickets WHERE order_id=@order_id)
        THROW 50112,N'无权支付此订单。',1;
    IF USER_NAME()=N'u_passenger' AND @method<>N'模拟支付'
        THROW 50113,N'乘客只能使用模拟支付。',1;
    DECLARE @amount decimal(10,2);
    EXEC dbo.sp_PayOrder @order_id,@method,@amount OUTPUT;
    SELECT @amount AS amount;
END;
GO

CREATE OR ALTER PROCEDURE dbo.sp_GroupBooking
    @service int,@origin int,@dest int,@cards nvarchar(max),@kind int,@user int,@prefer nvarchar(10),@seat_type_id int=NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own bit=IIF(@@TRANCOUNT=0,1,0);
    BEGIN TRY
        IF @own=1 BEGIN TRAN;
        DECLARE @members TABLE (seq int PRIMARY KEY, passenger bigint);
        INSERT @members SELECT CONVERT(int,j.[key]),p.passenger_id
        FROM OPENJSON(@cards) j LEFT JOIN dbo.passenger p ON p.id_card=j.value;
        IF (SELECT COUNT(*) FROM @members)<2 OR EXISTS(SELECT 1 FROM @members WHERE passenger IS NULL)
            THROW 50093,N'团体票至少需要两名已登记乘客。',1;
        IF EXISTS (SELECT passenger FROM @members GROUP BY passenger HAVING COUNT(*)>1)
            THROW 50094,N'团体票乘客不能重复。',1;
        DECLARE @ord bigint,@ono varchar(32),@tid bigint,@tn varchar(32),@first varchar(32),
                @fare decimal(8,2),@seat varchar(10),@p bigint,@i int=0;
        EXEC dbo.sp_CreateOrder N'窗口',@user,N'团体',15,@ord OUTPUT,@ono OUTPUT;
        WHILE @i<(SELECT COUNT(*) FROM @members)
        BEGIN
            SELECT @p=passenger FROM @members WHERE seq=@i;
            EXEC dbo.sp_AddTicket @ord,@service,@origin,@dest,@p,@kind,@prefer,0,
                @tid OUTPUT,@tn OUTPUT,@fare OUTPUT,@seat OUTPUT,@seat_type_id;
            IF @i=0 SET @first=@tn;
            SET @i+=1;
        END;
        IF @own=1 COMMIT;
        SELECT @first AS ticket_no;
    END TRY
    BEGIN CATCH
        IF @own=1 AND XACT_STATE()<>0 ROLLBACK;
        THROW;
    END CATCH
END;
GO
CREATE OR ALTER VIEW dbo.vw_ActualBoarding AS
SELECT s.service_code,s.depart_date,COUNT(c.ticket_id) AS checked_count
FROM dbo.service s LEFT JOIN dbo.ticket t ON s.service_id=t.service_id
LEFT JOIN dbo.checkin c ON c.ticket_id=t.ticket_id
GROUP BY s.service_code,s.depart_date;
GO

CREATE OR ALTER VIEW dbo.vw_AdminStation AS
SELECT station_id AS record_id,station_name AS context,station_name,city,station_grade FROM dbo.station x;
GO
CREATE OR ALTER PROCEDURE dbo.sp_EditStation @id int, @station_name nvarchar(50), @city nvarchar(50), @station_grade nvarchar(10), @operator int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    UPDATE dbo.station SET station_name=@station_name, city=@city, station_grade=@station_grade WHERE station_id=@id;
    IF @@ROWCOUNT=0 THROW 50106,N'资料记录不存在。',1;
    INSERT dbo.oplog(user_id,action,target,detail) VALUES(@operator,N'资料维护',N'station',CONCAT(N'更新记录 ',@id));
    COMMIT;
END;
GO

CREATE OR ALTER VIEW dbo.vw_AdminLine AS
SELECT line_id AS record_id,line_code AS context,line_name,base_rate FROM dbo.line x;
GO
CREATE OR ALTER PROCEDURE dbo.sp_EditLine @id int, @line_name nvarchar(50), @base_rate decimal(6,4), @operator int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    UPDATE dbo.line SET line_name=@line_name, base_rate=@base_rate WHERE line_id=@id;
    IF @@ROWCOUNT=0 THROW 50106,N'资料记录不存在。',1;
    INSERT dbo.oplog(user_id,action,target,detail) VALUES(@operator,N'资料维护',N'line',CONCAT(N'更新记录 ',@id));
    COMMIT;
END;
GO

CREATE OR ALTER VIEW dbo.vw_AdminLineStop AS
SELECT line_station_id AS record_id,CONCAT(line_id,N' 号线 · 第 ',seq_no,N' 站（', (SELECT station_name FROM dbo.station WHERE station_id=x.station_id),N'）') AS context,arrive_offset_min,distance_from_start FROM dbo.line_station x;
GO
CREATE OR ALTER PROCEDURE dbo.sp_EditLineStop @id int, @arrive_offset_min int, @distance_from_start decimal(8,2), @operator int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    DECLARE @line int,@seq int;
    SELECT @line=line_id,@seq=seq_no FROM dbo.line_station WITH (UPDLOCK,HOLDLOCK)
    WHERE line_station_id=@id;
    IF (@seq=1 AND (@arrive_offset_min<>0 OR @distance_from_start<>0))
       OR EXISTS (SELECT 1 FROM dbo.line_station WITH (UPDLOCK,HOLDLOCK) WHERE line_id=@line AND
          ((seq_no=@seq-1 AND (arrive_offset_min>=@arrive_offset_min OR distance_from_start>=@distance_from_start))
        OR (seq_no=@seq+1 AND (arrive_offset_min<=@arrive_offset_min OR distance_from_start<=@distance_from_start))))
        THROW 50108,N'始发站时间和里程必须为零，后续站点时间和里程须依次递增。',1;
    UPDATE dbo.line_station SET arrive_offset_min=@arrive_offset_min, distance_from_start=@distance_from_start WHERE line_station_id=@id;
    IF @@ROWCOUNT=0 THROW 50106,N'资料记录不存在。',1;
    IF NOT EXISTS(SELECT 1 FROM dbo.line_station WHERE line_id=@line AND seq_no>@seq)
        UPDATE dbo.line SET total_distance=@distance_from_start WHERE line_id=@line;
    INSERT dbo.oplog(user_id,action,target,detail) VALUES(@operator,N'资料维护',N'line_station',CONCAT(N'更新记录 ',@id));
    COMMIT;
END;
GO

CREATE OR ALTER VIEW dbo.vw_AdminVehicle AS
SELECT vehicle_id AS record_id,vehicle_no AS context,vehicle_no,vehicle_type FROM dbo.vehicle x;
GO
CREATE OR ALTER PROCEDURE dbo.sp_EditVehicle @id int, @vehicle_no varchar(20), @vehicle_type nvarchar(30), @operator int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    UPDATE dbo.vehicle SET vehicle_no=@vehicle_no, vehicle_type=@vehicle_type WHERE vehicle_id=@id;
    IF @@ROWCOUNT=0 THROW 50106,N'资料记录不存在。',1;
    INSERT dbo.oplog(user_id,action,target,detail) VALUES(@operator,N'资料维护',N'vehicle',CONCAT(N'更新记录 ',@id));
    COMMIT;
END;
GO

CREATE OR ALTER VIEW dbo.vw_AdminSeatType AS
SELECT seat_type_id AS record_id,type_name AS context,type_name,price_factor FROM dbo.seat_type x;
GO
CREATE OR ALTER PROCEDURE dbo.sp_EditSeatType @id int, @type_name nvarchar(20), @price_factor decimal(4,2), @operator int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    UPDATE dbo.seat_type SET type_name=@type_name, price_factor=@price_factor WHERE seat_type_id=@id;
    IF @@ROWCOUNT=0 THROW 50106,N'资料记录不存在。',1;
    INSERT dbo.oplog(user_id,action,target,detail) VALUES(@operator,N'资料维护',N'seat_type',CONCAT(N'更新记录 ',@id));
    COMMIT;
END;
GO

CREATE OR ALTER VIEW dbo.vw_AdminStaff AS
SELECT user_id AS record_id,login_name AS context,user_name,role_id,window_no,is_active FROM dbo.sys_user x;
GO
CREATE OR ALTER PROCEDURE dbo.sp_EditStaff @id int, @user_name nvarchar(20), @role_id int, @window_no varchar(10), @is_active bit, @operator int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    IF @role_id NOT IN (1,2,3,5) OR @role_id IS NULL
        THROW 50114,N'请选择有效的工作人员角色。',1;
    IF @role_id=5 AND ISNULL(@window_no,'') NOT LIKE 'GATE_%'
        THROW 50115,N'请为检票员设置闸口号，例如 GATE1。',1;
    IF @id=@operator AND (@role_id<>1 OR @is_active<>1)
        THROW 50116,N'不能停用自己的管理员账号或修改自己的角色。',1;
    UPDATE dbo.sys_user SET user_name=@user_name, role_id=@role_id, window_no=@window_no, is_active=@is_active WHERE user_id=@id;
    IF @@ROWCOUNT=0 THROW 50106,N'资料记录不存在。',1;
    INSERT dbo.oplog(user_id,action,target,detail) VALUES(@operator,N'资料维护',N'sys_user',CONCAT(N'更新记录 ',@id));
    COMMIT;
END;
GO
CREATE OR ALTER VIEW dbo.vw_StationRoles AS
SELECT role_id,role_name,db_role,description FROM dbo.sys_role;
GO
CREATE OR ALTER VIEW dbo.vw_OperationLog AS
SELECT l.log_id,l.log_time,u.user_name,l.action,l.target,l.detail
FROM dbo.oplog l LEFT JOIN dbo.sys_user u ON l.user_id=u.user_id;
GO
CREATE OR ALTER VIEW dbo.vw_ScheduleOptions AS
SELECT 'line' AS kind,line_id AS id,CONCAT(line_code,N' · ',line_name) AS name,transport_mode FROM dbo.line WHERE is_active=1
UNION ALL SELECT 'vehicle',vehicle_id,CONCAT(vehicle_no,N' · ',transport_mode,N' · ',seat_capacity,N'座'),transport_mode FROM dbo.vehicle WHERE is_active=1
UNION ALL SELECT 'seat',seat_type_id,type_name,IIF(seat_type_id=1,N'公路',N'铁路') FROM dbo.seat_type
UNION ALL SELECT 'seat',0,N'硬座 + 硬卧（约 2:1）',N'铁路';
GO
CREATE OR ALTER PROCEDURE dbo.sp_PlanService @line int,@vehicle int,@day date,@clock time(0),@seat int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    IF NOT EXISTS (SELECT 1 FROM dbo.line l JOIN dbo.vehicle v ON l.transport_mode=v.transport_mode
      WHERE l.line_id=@line AND v.vehicle_id=@vehicle AND l.is_active=1 AND v.is_active=1)
        THROW 50100,N'请选择同一运输方式的有效线路和车辆。',1;
    IF EXISTS(SELECT 1 FROM dbo.service WITH (UPDLOCK,HOLDLOCK) WHERE depart_date=@day
      AND depart_time=@clock AND (line_id=@line OR vehicle_id=@vehicle))
        THROW 50101,N'该时段的线路或车辆已有班次。',1;
    DECLARE @id int,@mixed bit=IIF(@seat=0,1,0);
    IF @mixed=1 SET @seat=2;
    EXEC dbo.sp_CreateService @line,@vehicle,@day,@clock,@seat,@id OUTPUT,@mixed;
    COMMIT;
END;
GO
CREATE OR ALTER PROCEDURE dbo.sp_Reschedule @service int,@day date,@clock time(0),@vehicle int,@operator int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    DECLARE @old int,@line int,@cap int,@newcap int,@date date,@time time(0),@code varchar(20);
    SELECT @old=s.vehicle_id,@line=s.line_id,@cap=old_vehicle.seat_capacity,@date=s.depart_date,@time=s.depart_time,@code=l.line_code
    FROM dbo.service s WITH (UPDLOCK,HOLDLOCK) JOIN dbo.line l ON l.line_id=s.line_id
    JOIN dbo.vehicle old_vehicle ON old_vehicle.vehicle_id=s.vehicle_id
    WHERE s.service_id=@service AND s.status=N'待发车';
    IF @day<CONVERT(date,GETDATE()) OR (@day=CONVERT(date,GETDATE()) AND @clock<=CONVERT(time,GETDATE()))
        THROW 50107,N'请选择未来的发车时间。',1;
    IF @old IS NULL OR @date<CONVERT(date,GETDATE()) OR
       (@date=CONVERT(date,GETDATE()) AND @time<=CONVERT(time,GETDATE()))
        THROW 50102,N'仅待发车班次可调整。',1;
    SELECT @newcap=v.seat_capacity FROM dbo.vehicle v JOIN dbo.line l ON l.transport_mode=v.transport_mode
    WHERE v.vehicle_id=@vehicle AND l.line_id=@line AND v.is_active=1;
    IF @newcap IS NULL OR @newcap<>@cap THROW 50103,N'请选择同运输方式、同定员的替换车辆，以保留座位号。',1;
    IF EXISTS(SELECT 1 FROM dbo.service WITH (UPDLOCK,HOLDLOCK) WHERE service_id<>@service
      AND depart_date=@day AND depart_time=@clock AND (line_id=@line OR vehicle_id=@vehicle))
        THROW 50101,N'该时段的线路或车辆已有班次。',1;
    UPDATE dbo.service SET vehicle_id=@vehicle,depart_date=@day,depart_time=@clock,
      service_code=CONCAT(CONVERT(char(8),@day,112),'-',@code,'-',REPLACE(LEFT(CONVERT(char(8),@clock,108),5),':',''))
    WHERE service_id=@service;
    IF @old<>@vehicle INSERT dbo.service_notice(service_id,notice_type,old_value,new_value,content,created_by)
      VALUES(@service,N'换车',@old,@vehicle,N'班次更换车辆',@operator);
    IF @date<>@day OR @time<>@clock INSERT dbo.service_notice(service_id,notice_type,old_value,new_value,content,created_by)
      VALUES(@service,N'改点',CONCAT(@date,' ',@time),CONCAT(@day,' ',@clock),N'发车时间调整',@operator);
    COMMIT;
END;
GO

CREATE OR ALTER PROCEDURE dbo.sp_RefreshServices
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE s SET status=N'已发车'
    FROM dbo.service s JOIN dbo.vw_ServiceStops b ON b.service_id=s.service_id AND b.seq_no=1
    WHERE s.status=N'待发车' AND b.stop_at<=SYSDATETIME();
    EXEC dbo.sp_ReleaseExpiredOrders;
END;
GO

-- 一次查询当前售后页所需的不同区间。提交时在 sp_AddTicket 的班次锁内再验库存。
CREATE OR ALTER PROCEDURE dbo.sp_ChangeOptions @ids nvarchar(max)
AS
BEGIN
    SET NOCOUNT ON;
    WITH requests AS (
        SELECT DISTINCT s.line_id,t.from_seq,t.to_seq,t.ticket_type_id
        FROM dbo.ticket t JOIN dbo.service s ON s.service_id=t.service_id
        JOIN OPENJSON(@ids) j ON t.ticket_id=CONVERT(bigint,j.value)
        WHERE t.status=N'已售' AND t.original_ticket_id IS NULL
    )
    SELECT r.*,b.service_id,b.service_code,b.stop_at,a.seat_type_id,a.seat_type,a.remaining,
           dbo.fn_CalcFare(r.line_id,r.from_seq,r.to_seq,a.seat_type_id,r.ticket_type_id,CONVERT(date,b.stop_at)) AS fare
    FROM requests r JOIN dbo.vw_ServiceStops b ON b.line_id=r.line_id AND b.seq_no=r.from_seq
    CROSS APPLY dbo.fn_ClassAvailability(b.service_id,r.from_seq,r.to_seq) a
    WHERE b.status IN (N'待发车',N'已发车') AND b.stop_at>SYSDATETIME() AND a.remaining>0
    ORDER BY b.stop_at,b.service_id,a.seat_type_id;
END;
GO
GRANT EXECUTE ON dbo.sp_ChangeOptions TO db_ticket_clerk;
-- 登录、后台任务和业务身份分开授权。
GRANT EXECUTE ON dbo.sp_LoginStaff TO u_login;
GRANT EXECUTE ON dbo.sp_CurrentStaff TO u_login;
GRANT EXECUTE ON dbo.sp_IdentifyPassenger TO u_login;
GRANT EXECUTE ON dbo.sp_RefreshServices TO u_jobs;
GRANT EXECUTE ON dbo.sp_FillDemoServices TO u_jobs;

GRANT SELECT ON dbo.vw_BookingStations TO db_ticket_passenger, db_ticket_clerk;
GRANT SELECT ON dbo.vw_BookingOptions TO db_ticket_passenger, db_ticket_clerk;
GRANT SELECT ON dbo.vw_BookingTypes TO db_ticket_passenger, db_ticket_clerk;
GRANT SELECT ON dbo.vw_MyTickets TO db_ticket_passenger, db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_OpenTicket TO db_ticket_passenger, db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_OrderHistory TO db_ticket_passenger, db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_BookForSession TO db_ticket_passenger, db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_PayForSession TO db_ticket_passenger, db_ticket_clerk;

GRANT SELECT ON dbo.vw_AfterSales TO db_ticket_clerk;
GRANT SELECT ON dbo.vw_ActualBoarding TO db_ticket_gate, db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_FindPassenger TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_GroupBooking TO db_ticket_clerk;

GRANT SELECT ON dbo.vw_ScheduleOptions TO db_ticket_dispatcher;
GRANT SELECT ON dbo.vw_FareRules TO db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_AdjustFare TO db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_PlanService TO db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_Reschedule TO db_ticket_dispatcher;

GRANT SELECT ON dbo.vw_LineRevenue TO db_ticket_admin;
GRANT SELECT ON dbo.vw_StationRoles TO db_ticket_admin;
GRANT SELECT ON dbo.vw_OperationLog TO db_ticket_admin;
GRANT SELECT ON dbo.vw_AdminStation TO db_ticket_admin;
GRANT EXECUTE ON dbo.sp_EditStation TO db_ticket_admin;
GRANT SELECT ON dbo.vw_AdminLine TO db_ticket_admin;
GRANT EXECUTE ON dbo.sp_EditLine TO db_ticket_admin;
GRANT SELECT ON dbo.vw_AdminLineStop TO db_ticket_admin;
GRANT EXECUTE ON dbo.sp_EditLineStop TO db_ticket_admin;
GRANT SELECT ON dbo.vw_AdminVehicle TO db_ticket_admin;
GRANT EXECUTE ON dbo.sp_EditVehicle TO db_ticket_admin;
GRANT SELECT ON dbo.vw_AdminSeatType TO db_ticket_admin;
GRANT EXECUTE ON dbo.sp_EditSeatType TO db_ticket_admin;
GRANT SELECT ON dbo.vw_AdminStaff TO db_ticket_admin;
GRANT EXECUTE ON dbo.sp_EditStaff TO db_ticket_admin;
GO
