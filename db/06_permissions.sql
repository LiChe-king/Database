/* ============================================================================
   车站售票管理系统 —— 数据库结构脚本（第 6 部分：角色与权限）
   对应报告：4.3 视图设计（安全性与访问控制）、5.3 物理结构优化（权限控制设计）
   ----------------------------------------------------------------------------
   设计思想：
   采用"基表不授权 + 视图/存储过程授权"的方式。
   SQL Server 的所属权链（ownership chaining）保证：当访问路径为
   视图 / 存储过程 → 基表 且二者同属 dbo 时，不检查基表权限，
   因此可以对业务角色 DENY 基表 SELECT，只开放视图与存储过程。
   这样既能防止越权查询整表，也避免了在应用层做权限判断。
   ============================================================================ */

USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO

/* ----------------------------------------------------------------------------
   一、数据库角色
   ---------------------------------------------------------------------------- */
IF DATABASE_PRINCIPAL_ID(N'db_ticket_admin') IS NULL
    CREATE ROLE db_ticket_admin;
GO
IF DATABASE_PRINCIPAL_ID(N'db_ticket_clerk') IS NULL
    CREATE ROLE db_ticket_clerk;
GO
IF DATABASE_PRINCIPAL_ID(N'db_ticket_dispatcher') IS NULL
    CREATE ROLE db_ticket_dispatcher;
GO
IF DATABASE_PRINCIPAL_ID(N'db_ticket_passenger') IS NULL
    CREATE ROLE db_ticket_passenger;
GO


/* ----------------------------------------------------------------------------
   二、测试用数据库用户（WITHOUT LOGIN，便于 EXECUTE AS 演示权限效果）
   ---------------------------------------------------------------------------- */
IF USER_ID(N'u_clerk') IS NULL
    CREATE USER u_clerk WITHOUT LOGIN;
GO
IF USER_ID(N'u_dispatcher') IS NULL
    CREATE USER u_dispatcher WITHOUT LOGIN;
GO
IF USER_ID(N'u_passenger') IS NULL
    CREATE USER u_passenger WITHOUT LOGIN;
GO

IF NOT EXISTS (SELECT 1 FROM sys.database_role_members rm
                JOIN sys.database_principals r ON r.principal_id = rm.role_principal_id
                JOIN sys.database_principals u ON u.principal_id = rm.member_principal_id
               WHERE r.name = N'db_ticket_clerk' AND u.name = N'u_clerk')
    ALTER ROLE db_ticket_clerk ADD MEMBER u_clerk;
GO
IF NOT EXISTS (SELECT 1 FROM sys.database_role_members rm
                JOIN sys.database_principals r ON r.principal_id = rm.role_principal_id
                JOIN sys.database_principals u ON u.principal_id = rm.member_principal_id
               WHERE r.name = N'db_ticket_dispatcher' AND u.name = N'u_dispatcher')
    ALTER ROLE db_ticket_dispatcher ADD MEMBER u_dispatcher;
GO
IF NOT EXISTS (SELECT 1 FROM sys.database_role_members rm
                JOIN sys.database_principals r ON r.principal_id = rm.role_principal_id
                JOIN sys.database_principals u ON u.principal_id = rm.member_principal_id
               WHERE r.name = N'db_ticket_passenger' AND u.name = N'u_passenger')
    ALTER ROLE db_ticket_passenger ADD MEMBER u_passenger;
GO


/* ----------------------------------------------------------------------------
   三、管理员：读写全部基表 + 执行全部过程
   ---------------------------------------------------------------------------- */
GRANT SELECT, INSERT, UPDATE, DELETE ON SCHEMA::dbo TO db_ticket_admin;
GRANT EXECUTE ON SCHEMA::dbo TO db_ticket_admin;
GO


/* ----------------------------------------------------------------------------
   四、售票员：只能看视图、只能走存储过程
   ---------------------------------------------------------------------------- */
GRANT SELECT ON dbo.vw_ServiceTimetable TO db_ticket_clerk;
GRANT SELECT ON dbo.vw_TicketDetail    TO db_ticket_clerk;
GRANT SELECT ON dbo.vw_ClerkDailySales TO db_ticket_clerk;
GRANT SELECT ON dbo.vw_ServiceLoadFactor TO db_ticket_clerk;

GRANT EXECUTE ON dbo.sp_QueryTimetable      TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_QueryAvailableSeats TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_ShowSegmentOccupancy TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_CreateOrder         TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_AddTicket           TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_SellTicket          TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_PayOrder            TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_RefundGroupOrder    TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_RefundTicket        TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_ChangeTicket        TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_CheckIn             TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_ReleaseExpiredOrders TO db_ticket_clerk;
GRANT SELECT ON dbo.fn_GetAvailability TO db_ticket_clerk;   -- 内联表值函数需 SELECT 权限
GRANT EXECUTE ON dbo.fn_CalcFare       TO db_ticket_clerk;   -- 标量函数需 EXECUTE 权限

/* 关键：拒绝基表直查，只能通过视图与存储过程访问 */
DENY SELECT ON dbo.ticket       TO db_ticket_clerk;
DENY SELECT ON dbo.ticket_order TO db_ticket_clerk;
DENY SELECT ON dbo.payment      TO db_ticket_clerk;
DENY SELECT ON dbo.passenger    TO db_ticket_clerk;
DENY SELECT ON dbo.refund       TO db_ticket_clerk;
GO


/* ----------------------------------------------------------------------------
   五、调度员：管班次与票价，不碰钱和票
   ---------------------------------------------------------------------------- */
GRANT SELECT ON dbo.line           TO db_ticket_dispatcher;
GRANT SELECT ON dbo.line_station   TO db_ticket_dispatcher;
GRANT SELECT ON dbo.station        TO db_ticket_dispatcher;
GRANT SELECT ON dbo.vehicle        TO db_ticket_dispatcher;
GRANT SELECT ON dbo.seat_type      TO db_ticket_dispatcher;
GRANT SELECT ON dbo.fare_rule      TO db_ticket_dispatcher;
GRANT SELECT ON dbo.service        TO db_ticket_dispatcher;
GRANT SELECT ON dbo.service_seat   TO db_ticket_dispatcher;
GRANT SELECT ON dbo.service_notice TO db_ticket_dispatcher;
GRANT SELECT ON dbo.segment_occupancy TO db_ticket_dispatcher;
GRANT SELECT ON dbo.vw_ServiceTimetable TO db_ticket_dispatcher;
GRANT SELECT ON dbo.vw_ServiceLoadFactor TO db_ticket_dispatcher;

GRANT EXECUTE ON dbo.sp_CreateService       TO db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_GenServiceSeats     TO db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_StopService         TO db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_QueryTimetable      TO db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_ShowSegmentOccupancy TO db_ticket_dispatcher;

DENY SELECT ON dbo.ticket       TO db_ticket_dispatcher;
DENY SELECT ON dbo.ticket_order TO db_ticket_dispatcher;
DENY SELECT ON dbo.payment      TO db_ticket_dispatcher;
GO


/* ----------------------------------------------------------------------------
   六、乘客（自助端）：只能查时刻表与余票
   ---------------------------------------------------------------------------- */
GRANT SELECT ON dbo.vw_ServiceTimetable TO db_ticket_passenger;
GRANT EXECUTE ON dbo.sp_QueryTimetable  TO db_ticket_passenger;
GRANT SELECT ON dbo.fn_GetAvailability TO db_ticket_passenger;
DENY SELECT ON dbo.ticket       TO db_ticket_passenger;
DENY SELECT ON dbo.ticket_order TO db_ticket_passenger;
DENY SELECT ON dbo.passenger    TO db_ticket_passenger;
GO


/* ----------------------------------------------------------------------------
   七、权限验证脚本（答辩时现场演示用，按需逐条执行）
   ----------------------------------------------------------------------------
   -- 1) 售票员只能看到视图，直查基表被拒绝
   EXECUTE AS USER = N'u_clerk';
       SELECT TOP 5 * FROM dbo.vw_TicketDetail;   -- 成功
       SELECT TOP 5 * FROM dbo.ticket;            -- 报错：拒绝了对对象 'ticket' 的 SELECT 权限
   REVERT;

   -- 2) 乘客只能查时刻表
   EXECUTE AS USER = N'u_passenger';
       EXEC dbo.sp_QueryTimetable @from_station_id = 1, @to_station_id = 3,
                                  @depart_date = '2026-12-05';   -- 成功
       SELECT * FROM dbo.ticket;                                  -- 报错
   REVERT;

   -- 3) 调度员不能动钱
   EXECUTE AS USER = N'u_dispatcher';
       SELECT * FROM dbo.payment;                 -- 报错
   REVERT;
   ---------------------------------------------------------------------------- */

PRINT N'角色与权限配置完成（4 个角色、3 个测试用户）。';
GO
