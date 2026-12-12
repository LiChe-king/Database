USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO
-- 认证仅返回登录身份，不向应用返回口令散列。
CREATE OR ALTER PROCEDURE dbo.sp_LoginStaff @login varchar(20), @hash varchar(64)
AS
SELECT u.user_id, u.user_name, u.window_no, r.role_code, r.role_name
FROM dbo.sys_user u JOIN dbo.sys_role r ON u.role_id=r.role_id
WHERE u.login_name=@login AND u.pwd_hash=@hash AND u.is_active=1;
GO
CREATE OR ALTER PROCEDURE dbo.sp_FindPassenger @card varchar(18)
AS
SELECT passenger_id, passenger_name FROM dbo.passenger WHERE id_card=@card;
GO
CREATE OR ALTER VIEW dbo.vw_BookingStations AS
SELECT station_id, station_name FROM dbo.station;
GO
CREATE OR ALTER VIEW dbo.vw_BookingOptions AS
SELECT category, item_id, item_name FROM dbo.business_code
WHERE category IN ('preference','payment_method');
GO
CREATE OR ALTER VIEW dbo.vw_BookingTypes AS
SELECT ticket_type_id, type_name FROM dbo.ticket_type WHERE needs_seat=1;
GO
CREATE OR ALTER VIEW dbo.vw_FareRules AS
SELECT f.fare_rule_id, l.line_name, a.station_name AS origin, b.station_name AS destination,
       t.type_name, f.fare, f.valid_from, f.valid_to
FROM dbo.fare_rule f JOIN dbo.line l ON l.line_id=f.line_id
JOIN dbo.seat_type t ON t.seat_type_id=f.seat_type_id
JOIN dbo.line_station x ON x.line_id=f.line_id AND x.seq_no=f.from_seq
JOIN dbo.line_station y ON y.line_id=f.line_id AND y.seq_no=f.to_seq
JOIN dbo.station a ON a.station_id=x.station_id JOIN dbo.station b ON b.station_id=y.station_id;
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
GRANT EXECUTE ON dbo.sp_AdjustFare TO db_ticket_dispatcher;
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
CREATE OR ALTER PROCEDURE dbo.sp_OpenTicket @ticket varchar(32), @passenger bigint, @clerk int
AS
SELECT d.ticket_no,d.order_no,d.passenger_name,d.from_station,d.to_station,d.line_name,d.service_code,
       d.board_at,d.arrive_at,d.distance,d.seat_no,d.ticket_type,d.free_child_count,d.fare,d.status,
       d.pay_status,o.order_id,o.total_amount,
       (SELECT MIN(deadline) FROM (VALUES (o.expire_at),(d.board_at)) times(deadline)) AS expire_at
FROM dbo.vw_TicketDetail d JOIN dbo.ticket t ON d.ticket_id=t.ticket_id
JOIN dbo.ticket_order o ON o.order_id=t.order_id
WHERE d.ticket_no=@ticket AND ((t.passenger_id=@passenger AND o.channel=N'网站') OR o.user_id=@clerk);
GO

CREATE OR ALTER PROCEDURE dbo.sp_OrderHistory @passenger bigint, @clerk int
AS
SELECT d.order_no,d.ticket_no,d.service_code,d.from_station,d.to_station,d.board_at,d.arrive_at,d.fare,d.pay_status,d.status
FROM dbo.vw_TicketDetail d JOIN dbo.ticket t ON t.ticket_id=d.ticket_id
JOIN dbo.ticket_order o ON o.order_id=t.order_id
WHERE (t.passenger_id=@passenger AND o.channel=N'网站') OR o.user_id=@clerk
ORDER BY t.ticket_id DESC;
GO
CREATE OR ALTER PROCEDURE dbo.sp_GroupBooking
    @service int,@origin int,@dest int,@cards nvarchar(max),@kind int,@user int,@prefer nvarchar(10)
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
                @tid OUTPUT,@tn OUTPUT,@fare OUTPUT,@seat OUTPUT;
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
SELECT 'line' AS kind,line_id AS id,line_name AS name FROM dbo.line WHERE is_active=1
UNION ALL SELECT 'vehicle',vehicle_id,CONCAT(vehicle_no,N' · ',transport_mode,N' · ',seat_capacity,N'座') FROM dbo.vehicle WHERE is_active=1
UNION ALL SELECT 'seat',seat_type_id,type_name FROM dbo.seat_type;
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
    DECLARE @id int;
    EXEC dbo.sp_CreateService @line,@vehicle,@day,@clock,@seat,@id OUTPUT;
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
