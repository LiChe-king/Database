/* 每个业务角色绑定一个无登录数据库用户。网页只能使用固定身份，
   通过同属 dbo 的视图和存储过程读写业务数据。应用接口在 08 中授权。 */
USE StationTicketingDB;
SET QUOTED_IDENTIFIER ON;
GO

IF DATABASE_PRINCIPAL_ID(N'db_ticket_admin') IS NULL
    CREATE ROLE db_ticket_admin;
IF USER_ID(N'u_admin') IS NULL
    CREATE USER u_admin WITHOUT LOGIN;
IF IS_ROLEMEMBER(N'db_ticket_admin', N'u_admin') = 0
    ALTER ROLE db_ticket_admin ADD MEMBER u_admin;
GO

IF DATABASE_PRINCIPAL_ID(N'db_ticket_clerk') IS NULL
    CREATE ROLE db_ticket_clerk;
IF USER_ID(N'u_clerk') IS NULL
    CREATE USER u_clerk WITHOUT LOGIN;
IF IS_ROLEMEMBER(N'db_ticket_clerk', N'u_clerk') = 0
    ALTER ROLE db_ticket_clerk ADD MEMBER u_clerk;
GO

IF DATABASE_PRINCIPAL_ID(N'db_ticket_gate') IS NULL
    CREATE ROLE db_ticket_gate;
IF USER_ID(N'u_gate') IS NULL
    CREATE USER u_gate WITHOUT LOGIN;
IF IS_ROLEMEMBER(N'db_ticket_gate', N'u_gate') = 0
    ALTER ROLE db_ticket_gate ADD MEMBER u_gate;
GO

IF DATABASE_PRINCIPAL_ID(N'db_ticket_dispatcher') IS NULL
    CREATE ROLE db_ticket_dispatcher;
IF USER_ID(N'u_dispatcher') IS NULL
    CREATE USER u_dispatcher WITHOUT LOGIN;
IF IS_ROLEMEMBER(N'db_ticket_dispatcher', N'u_dispatcher') = 0
    ALTER ROLE db_ticket_dispatcher ADD MEMBER u_dispatcher;
GO

IF DATABASE_PRINCIPAL_ID(N'db_ticket_passenger') IS NULL
    CREATE ROLE db_ticket_passenger;
IF USER_ID(N'u_passenger') IS NULL
    CREATE USER u_passenger WITHOUT LOGIN;
IF IS_ROLEMEMBER(N'db_ticket_passenger', N'u_passenger') = 0
    ALTER ROLE db_ticket_passenger ADD MEMBER u_passenger;
GO

-- 登录和后台任务分开授权，不继承任何业务角色。
IF USER_ID(N'u_login') IS NULL CREATE USER u_login WITHOUT LOGIN;
IF USER_ID(N'u_jobs') IS NULL CREATE USER u_jobs WITHOUT LOGIN;
GO

-- 升级时收回旧版架构级、基表和内部过程授权。
REVOKE SELECT, INSERT, UPDATE, DELETE, EXECUTE ON SCHEMA::dbo FROM db_ticket_admin;
REVOKE SELECT ON dbo.vw_TicketDetail FROM db_ticket_clerk;
REVOKE SELECT ON dbo.vw_ClerkDailySales FROM db_ticket_clerk;
REVOKE SELECT ON dbo.vw_ServiceLoadFactor FROM db_ticket_clerk;
REVOKE SELECT ON dbo.fn_GetAvailability FROM db_ticket_clerk;
REVOKE EXECUTE ON dbo.sp_CreateOrder FROM db_ticket_clerk;
REVOKE EXECUTE ON dbo.sp_AddTicket FROM db_ticket_clerk;
REVOKE EXECUTE ON dbo.sp_SellTicket FROM db_ticket_clerk;
REVOKE EXECUTE ON dbo.sp_PayOrder FROM db_ticket_clerk;
REVOKE EXECUTE ON dbo.sp_ReleaseExpiredOrders FROM db_ticket_clerk;
REVOKE EXECUTE ON dbo.fn_CalcFare FROM db_ticket_clerk;
REVOKE SELECT ON dbo.line FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.line_station FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.station FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.vehicle FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.seat_type FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.fare_rule FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.service FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.service_seat FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.service_notice FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.segment_occupancy FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.vw_ServiceLoadFactor FROM db_ticket_dispatcher;
REVOKE EXECUTE ON dbo.sp_CreateService FROM db_ticket_dispatcher;
REVOKE EXECUTE ON dbo.sp_GenServiceSeats FROM db_ticket_dispatcher;
REVOKE SELECT ON dbo.fn_GetAvailability FROM db_ticket_passenger;
GO

-- 报表只读。管理操作由 08 的资料维护接口处理。
GRANT SELECT ON dbo.vw_ClerkDailySales TO db_ticket_admin;
GRANT SELECT ON dbo.vw_ServiceLoadFactor TO db_ticket_admin;
GRANT SELECT ON dbo.vw_RefundSummary TO db_ticket_admin;

-- 购票、售后及站务。
GRANT SELECT ON dbo.vw_ServiceTimetable TO db_ticket_dispatcher, db_ticket_clerk, db_ticket_passenger;
GRANT SELECT ON dbo.vw_ServiceStops TO db_ticket_passenger, db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_QueryTimetable TO db_ticket_passenger, db_ticket_clerk, db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_QueryAvailableSeats TO db_ticket_passenger, db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_ShowSegmentOccupancy TO db_ticket_clerk, db_ticket_dispatcher;
GRANT EXECUTE ON dbo.sp_RefundTicket TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_RefundGroupOrder TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_ChangeTicket TO db_ticket_clerk;
GRANT EXECUTE ON dbo.sp_CheckIn TO db_ticket_clerk, db_ticket_gate;
GRANT EXECUTE ON dbo.sp_StopService TO db_ticket_dispatcher;
GO
