from contextlib import closing

from flask import g, has_request_context, session
import pyodbc

import config


def connect(database="StationTicketingDB"):
    return pyodbc.connect(config.connection_string(database), autocommit=True, timeout=5)


# 调用方不能通过表单指定数据库用户。授权装饰器核验员工后才设置业务身份。
USERS = {
    "ADMIN": "u_admin",
    "CLERK": "u_clerk",
    "DISPATCHER": "u_dispatcher",
    "GATE": "u_gate",
    "PASSENGER": "u_passenger",
    "LOGIN": "u_login",
    "JOBS": "u_jobs",
}


def query(connection, sql, *params):
    with closing(connection.cursor()) as cursor:
        cursor.execute(sql, *params)
        result = []
        while True:
            if cursor.description:
                names = [column[0] for column in cursor.description]
                result = [dict(zip(names, row)) for row in cursor.fetchall()]
            if not cursor.nextset():
                return result


def scoped_query(connection, role, actor, sql, *params):
    """身份只在当前连接内有效，异常时也要先恢复执行上下文再归还连接。"""
    user = USERS[role]
    if actor is not None:
        query(connection, "EXEC sys.sp_set_session_context N'actor', ?, 1", actor)
    # 固定白名单生成独立批次，确保执行身份在下一条参数化查询中仍然有效。
    query(connection, f"EXECUTE AS USER = N'{user}'")
    try:
        return query(connection, sql, *params)
    finally:
        query(connection, "REVERT")


def rows(sql, *params):
    with closing(connect()) as connection:
        if not has_request_context():
            return scoped_query(connection, "JOBS", None, sql, *params)
        role = g.get("db_role", "LOGIN")
        actor = session.get("passenger_id") if role == "PASSENGER" else session.get("uid")
        return scoped_query(connection, role, actor, sql, *params)


SELL = "EXEC dbo.sp_BookForSession ?,?,?,?,?,?,?,?"
PAY = "EXEC dbo.sp_PayForSession ?,?"


REFUND = """
DECLARE @rate decimal(4,2), @fee decimal(8,2), @net decimal(8,2);
EXEC dbo.sp_RefundTicket ?,?,?,@rate OUTPUT,@fee OUTPUT,@net OUTPUT;
SELECT @fee AS fee, @net AS net;
"""

CHANGE = """
DECLARE @id bigint,@no varchar(32),@seat varchar(10),@diff decimal(8,2);
EXEC dbo.sp_ChangeTicket ?,?,?,N'无',@id OUTPUT,@no OUTPUT,@seat OUTPUT,@diff OUTPUT,?;
SELECT @no AS number,@seat AS seat,@diff AS difference;
"""

STOP = """
DECLARE @count int;
EXEC dbo.sp_StopService ?,?,?,@count OUTPUT;
SELECT @count AS refunded;
"""
