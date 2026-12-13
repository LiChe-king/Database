"""在本机演示库上显式运行，写操作全部回滚，序列号可能跳号。"""
from contextlib import closing
from decimal import Decimal
from pathlib import Path
import sys
import unittest

import pyodbc

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import db


class DatabaseTests(unittest.TestCase):
    def setUp(self):
        self.conn = db.connect()
        self.addCleanup(self.conn.close)
        self.addCleanup(self.sql, "IF @@TRANCOUNT > 0 ROLLBACK")
        self.sql("BEGIN TRAN")

    def sql(self, statement, *args):
        return db.query(self.conn, statement, *args)

    def as_user(self, role, actor, statement, *args):
        # 同一事务模拟多个身份。生产请求各自使用独立的只读上下文。
        self.sql("EXEC sys.sp_set_session_context N'actor', ?", actor)
        return db.scoped_query(self.conn, role, None, statement, *args)

    def railway(self):
        rows = self.sql("""
            SELECT TOP (2) s.service_id, s.depart_date, a.station_id AS origin, b.station_id AS dest
            FROM dbo.service s JOIN dbo.line l ON s.line_id=l.line_id
            JOIN dbo.line_station a ON a.line_id=l.line_id AND a.seq_no=1
            JOIN dbo.line_station b ON b.line_id=l.line_id AND b.seq_no=3
            WHERE l.line_code='TL01' AND s.status=N'待发车' AND s.depart_date>CAST(GETDATE() AS date)
              AND (SELECT COUNT(*) FROM dbo.fn_ClassAvailability(s.service_id,1,3) WHERE remaining>=2)=2
            ORDER BY s.depart_date,s.depart_time
        """)
        self.assertEqual(len(rows), 2, "请先补齐未来的铁路演示班次")
        return rows

    def test_rail_class_inventory_and_change(self):
        source, target = self.railway()
        sid = source["service_id"]

        def availability():
            rows = self.as_user("PASSENGER", 1, "EXEC dbo.sp_QueryTimetable ?,?,?,?",
                                source["origin"], source["dest"], source["depart_date"], "铁路")
            return {r["seat_type_id"]: r for r in rows if r["service_id"] == sid}

        before = availability()
        self.assertEqual([before[k]["total_seats"] for k in (2, 4)], [40, 20])
        self.assertGreater(before[4]["adult_fare"], before[2]["adult_fare"])
        ticket = self.as_user("PASSENGER", 1, db.SELL, sid, 1, 3, 1, 1, "靠窗", 0, 4)[0]
        old = self.as_user("PASSENGER", 1, "EXEC dbo.sp_OpenTicket ?", ticket["ticket_no"])[0]
        self.assertEqual(old["seat_type"], before[4]["seat_type"])
        self.assertEqual(old["fare"], before[4]["adult_fare"])
        self.assertIn(old["seat_no"][-1], "AD")
        after = availability()
        self.assertEqual(after[4]["remaining"], before[4]["remaining"]-1)
        self.assertEqual(after[2]["remaining"], before[2]["remaining"])
        self.as_user("PASSENGER", 1, db.PAY, old["order_id"], "模拟支付")
        options = self.as_user("CLERK", 2, "EXEC dbo.sp_ChangeOptions ?", str([old["ticket_id"]]))
        quote = next(r for r in options if r["service_id"] == target["service_id"] and r["seat_type_id"] == 2)
        changed = self.as_user("CLERK", 2, db.CHANGE, old["ticket_id"], target["service_id"], 2, 2)[0]
        self.assertEqual(changed["difference"], quote["fare"]-old["fare"])
        self.assertEqual(availability()[4]["remaining"], before[4]["remaining"])
        new = self.as_user("PASSENGER", 1, "EXEC dbo.sp_OpenTicket ?", changed["number"])[0]
        self.assertEqual(new["seat_type"], quote["seat_type"])
        self.as_user("CLERK", 2, db.REFUND, new["ticket_id"], 2, "回滚测试")
        self.assertFalse(self.sql("EXEC dbo.sp_CheckConsistency"))
        self.net()

    def test_rail_sold_out_no_fallback(self):
        sid = self.railway()[0]["service_id"]
        seats = self.as_user("CLERK", 2, "EXEC dbo.sp_QueryAvailableSeats ?,1,3,N'无',4", sid)
        for i in range(len(seats)):
            self.as_user("CLERK", 2, db.SELL, sid, 1, 3, i+1, 1, "无", 0, 4)
        rows = self.sql("SELECT * FROM dbo.fn_ClassAvailability(?,1,3) ORDER BY seat_type_id", sid)
        self.assertEqual(rows[1]["remaining"], 0)
        self.assertGreater(rows[0]["remaining"], 0)
        with self.assertRaisesRegex(pyodbc.Error, "50035"):
            self.as_user("CLERK", 2, db.SELL, sid, 1, 3, 100, 1, "无", 0, 4)

    def test_mixed_class_must_be_explicit(self):
        with self.assertRaisesRegex(pyodbc.Error, "50118"):
            self.as_user("PASSENGER", 1, db.SELL, self.railway()[0]["service_id"], 1, 3, 1, 1, "无", 0, None)

    def test_dispatch_rejects_rail_class_on_bus(self):
        with self.assertRaisesRegex(pyodbc.Error, "50117"):
            self.as_user("DISPATCHER", 27, """
                DECLARE @day date=DATEADD(day,30,GETDATE());
                EXEC dbo.sp_PlanService 1,1,@day,'06:30',0
            """)

    def test_permissions(self):
        for role, user in db.USERS.items():
            with self.subTest(role=role), closing(db.connect()) as conn:
                before = db.query(conn, "SELECT USER_NAME() AS name")
                result = db.scoped_query(conn, role, 2, """
                    SELECT USER_NAME() AS name,
                           HAS_PERMS_BY_NAME('dbo.ticket','OBJECT','SELECT') AS raw_read,
                           HAS_PERMS_BY_NAME('dbo.ticket','OBJECT','UPDATE') AS raw_write,
                           HAS_PERMS_BY_NAME('dbo.sp_ChangeTicket','OBJECT','EXECUTE') AS can_change,
                           HAS_PERMS_BY_NAME('dbo.sp_CheckIn','OBJECT','EXECUTE') AS can_check,
                           HAS_PERMS_BY_NAME('dbo.sp_AdjustFare','OBJECT','EXECUTE') AS can_price,
                           HAS_PERMS_BY_NAME('dbo.sp_EditStaff','OBJECT','EXECUTE') AS can_edit
                """)[0]
                self.assertEqual(result["name"], user)
                self.assertFalse(result["raw_read"] or result["raw_write"])
                self.assertEqual(bool(result["can_change"]), role == "CLERK")
                self.assertEqual(bool(result["can_check"]), role in ("CLERK", "GATE"))
                self.assertEqual(bool(result["can_price"]), role == "DISPATCHER")
                self.assertEqual(bool(result["can_edit"]), role == "ADMIN")
                with self.assertRaisesRegex(pyodbc.Error, "229"):
                    db.scoped_query(conn, role, None, "SELECT TOP 0 * FROM dbo.ticket")
                self.assertEqual(before, db.query(conn, "SELECT USER_NAME() AS name"))

    def services(self):
        choices = self.sql("""
            SELECT TOP (2) s.service_id FROM dbo.vw_ServiceStops s
            CROSS APPLY dbo.fn_GetAvailability(s.service_id, 1, 3) AS seats
            WHERE s.line_id=1 AND s.seq_no=1 AND s.status=N'待发车'
              AND s.stop_at>DATEADD(hour, 3, GETDATE()) AND seats.remaining>=2
            ORDER BY s.stop_at
        """)
        return [row["service_id"] for row in choices]

    def book(self):
        source, target = self.services()
        ticket = self.as_user("PASSENGER", 1, db.SELL, source, 1, 3, 2, 1, "无", 0, 1)[0]
        opened = self.as_user("PASSENGER", 1, "EXEC dbo.sp_OpenTicket ?", ticket["ticket_no"])[0]
        self.assertFalse(self.as_user("PASSENGER", 2, "EXEC dbo.sp_OpenTicket ?", ticket["ticket_no"]))
        return opened, target

    def net(self):
        row = self.sql("""
            SELECT (SELECT SUM(total_amount) FROM dbo.vw_ClerkDailySales) AS cash,
                   (SELECT SUM(revenue) FROM dbo.vw_LineRevenue) AS revenue
        """)[0]
        self.assertEqual(row["cash"], row["revenue"])
        return row["cash"]

    def test_cannot_pay_another_passengers_order(self):
        old, _ = self.book()
        with self.assertRaisesRegex(pyodbc.Error, "50112"):
            self.as_user("PASSENGER", 2, db.PAY, old["order_id"], "模拟支付")

    def change(self, rate):
        old, target = self.book()
        self.as_user("PASSENGER", 1, db.PAY, old["order_id"], "模拟支付")
        self.sql("UPDATE dbo.line SET base_rate=? WHERE line_id=1", rate)
        change = self.as_user("CLERK", 2, db.CHANGE, old["ticket_id"], target, 2, 1)[0]
        new = self.as_user("PASSENGER", 1, "EXEC dbo.sp_OpenTicket ?", change["number"])[0]
        original = self.as_user("PASSENGER", 1, "EXEC dbo.sp_OpenTicket ?", old["ticket_no"])[0]
        self.assertEqual(original["pay_status"], "已改签")
        self.assertEqual(original["replacement_no"], new["ticket_no"])
        self.assertEqual(new["original_no"], old["ticket_no"])
        self.assertEqual(new["channel"], "网站")
        self.assertEqual(new["fare"] - old["fare"], change["difference"])
        payment = self.sql("SELECT amount FROM dbo.payment WHERE order_id=?", new["order_id"])
        self.assertEqual(payment, [{"amount": change["difference"]}])
        self.assertFalse(self.sql("EXEC dbo.sp_CheckConsistency"))
        return new

    def test_supplement_and_refund(self):
        baseline = self.net()
        new = self.change("0.35")
        self.assertGreater(new["change_difference"], 0)
        self.assertEqual(self.net(), baseline + new["fare"])
        result = self.as_user("CLERK", 2, db.REFUND, new["ticket_id"], 2, "回滚测试")[0]
        self.assertEqual(self.net(), baseline + result["fee"])
        self.assertFalse(self.sql("EXEC dbo.sp_CheckConsistency"))

    def test_negative_difference_and_repeat_change(self):
        baseline = self.net()
        new = self.change("0.20")
        self.assertLess(new["change_difference"], 0)
        self.assertEqual(self.net(), baseline + new["fare"])
        with self.assertRaisesRegex(pyodbc.Error, "50068"):
            self.as_user("CLERK", 2, db.CHANGE, new["ticket_id"], self.services()[0], 2, 1)

    def test_group_and_order_ownership(self):
        source, target = self.services()
        number = self.as_user(
            "CLERK", 2, "EXEC dbo.sp_GroupBooking ?,1,3,?,1,2,N'无'",
            source, '["450102199001010001","450102199001010002"]',
        )[0]["ticket_no"]
        ticket = self.as_user("CLERK", 2, "EXEC dbo.sp_OpenTicket ?", number)[0]
        self.as_user("CLERK", 2, db.PAY, ticket["order_id"], "现金")
        result = self.as_user("CLERK", 3, db.CHANGE, ticket["ticket_id"], target, 3, 1)[0]
        self.assertEqual(result["difference"], Decimal("0.00"))
        other = self.as_user("CLERK", 2, "EXEC dbo.sp_OpenTicket ?", result["number"])[0]
        self.assertEqual(other["channel"], "窗口")
        self.assertFalse(self.as_user("CLERK", 3, "EXEC dbo.sp_OpenTicket ?", result["number"]))
        group = self.as_user("CLERK", 2, "EXEC dbo.sp_OpenTicket ?", number)[0]
        self.assertEqual(group["pay_status"], "已支付")
        self.assertEqual(group["total_amount"], ticket["fare"])
        self.assertTrue(self.sql("""
            SELECT 1 AS logged FROM dbo.oplog WHERE user_id=3 AND action=N'改签'
              AND target=? AND detail LIKE ?
        """, ticket["order_no"], "%" + result["number"] + "%"))
        self.assertFalse(self.sql("EXEC dbo.sp_CheckConsistency"))


if __name__ == "__main__":
    unittest.main()
