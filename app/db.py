from contextlib import closing
import pyodbc
import config


def connect(database="StationTicketingDB"):
    return pyodbc.connect(config.connection_string(database), autocommit=True, timeout=5)


def rows(sql, *params):
    """每次借用 ODBC 池中连接，让存储过程管理事务。"""
    with closing(connect()) as connection:
        with closing(connection.cursor()) as cursor:
            cursor.execute(sql, *params)
            while cursor.description is None:
                if not cursor.nextset():
                    return []
            names = [column[0] for column in cursor.description]
            return [dict(zip(names, row)) for row in cursor.fetchall()]


SELL = """
DECLARE @o bigint, @n varchar(32), @t bigint, @tn varchar(32), @f decimal(8,2), @s varchar(10);
EXEC dbo.sp_SellTicket ?,?,?,?,?,?,?,?,?,
    @o OUTPUT,@n OUTPUT,@t OUTPUT,@tn OUTPUT,@f OUTPUT,@s OUTPUT;
SELECT @o AS order_id, @tn AS ticket_no;
"""

PAY = """
DECLARE @amount decimal(10,2);
EXEC dbo.sp_PayOrder ?,?,@amount OUTPUT;
SELECT @amount AS amount;
"""

REFUND = """
DECLARE @rate decimal(4,2), @fee decimal(8,2), @net decimal(8,2);
EXEC dbo.sp_RefundTicket ?,?,?,@rate OUTPUT,@fee OUTPUT,@net OUTPUT;
SELECT @fee AS fee, @net AS net;
"""

CHANGE = """
DECLARE @id bigint,@no varchar(32),@seat varchar(10),@diff decimal(8,2);
EXEC dbo.sp_ChangeTicket ?,?,?,N'无',@id OUTPUT,@no OUTPUT,@seat OUTPUT,@diff OUTPUT;
SELECT @no AS number,@seat AS seat,@diff AS difference;
"""

STOP = """
DECLARE @count int;
EXEC dbo.sp_StopService ?,?,?,@count OUTPUT;
SELECT @count AS refunded;
"""
