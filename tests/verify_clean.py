"""在独立的随机命名测试库中验证 01–08。只清理本次成功创建的测试库。"""
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
import re
import sys
import unittest
import uuid
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

import pyodbc

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import db
import startup
from app import app


class WebTests(unittest.TestCase):
    """仅在一次性测试库上执行真实提交。"""

    def setUp(self):
        with closing(db.connect()) as conn:
            name = db.query(conn, "SELECT DB_NAME() AS db")[0]["db"]
        if not re.fullmatch(r"StationTest_[0-9a-f]{32}", name):
            self.skipTest("网页提交仅限 verify_clean.py 创建的独立测试库")

    def test_guest_search_and_login_return(self):
        client = app.test_client()
        home = client.get("/").get_data(as_text=True)
        for label in ("桂行客运", "南宁东站", "公路购票", "铁路购票", "工作人员入口"):
            self.assertIn(label, home)
        for path in ("/guide", "/timetable?mode=铁路", "/timetable?mode=公路", "/search?mode=公路"):
            self.assertEqual(client.get(path).status_code, 200)
        self.assertIn("柳州", client.get("/timetable?mode=铁路").get_data(as_text=True))
        response = client.get("/search?mode=铁路")
        self.assertIn("登录并继续预订", response.get_data(as_text=True))
        self.assertNotIn('action="/book"', response.get_data(as_text=True))
        self.assertEqual(client.post("/book").status_code, 302)
        self.assertEqual(client.get("/orders").status_code, 302)
        from html import unescape
        link = next(unescape(url) for url in re.findall(r'href="([^"]+)"', response.get_data(as_text=True))
                    if "seat=4" in url and "trip=" in url)
        page = client.post(link, data=dict(kind="passenger", card="450102199001010001",
                                         phone="13810000001"), follow_redirects=True)
        self.assertEqual(page.status_code, 200)
        self.assertIn("data-auto", page.get_data(as_text=True))
        self.assertIn("下单占座 · 硬卧", page.get_data(as_text=True))
        unavailable = client.get(page.request.full_path.replace("seat=4", "seat=999"))
        self.assertIn("请重新选择", unavailable.get_data(as_text=True))
        self.assertNotIn("data-auto", unavailable.get_data(as_text=True))
        self.assertEqual(client.get("/booking?day=0001-01-01").status_code, 400)
        self.assertEqual(client.get("/reports").status_code, 403)

    def test_staff_pages(self):
        for login, pages in {
            "user01": ["/reports", "/admin/station", "/admin/log", "/admin/user"],
            "user02": ["/booking", "/service", "/orders", "/checkin", "/boarding"],
            "user27": ["/dispatch", "/schedule"],
            "user47": ["/checkin", "/boarding"],
        }.items():
            client = app.test_client()
            client.post("/", data=dict(login=login, password="123456"))
            for endpoint in pages:
                with self.subTest(login=login, path=endpoint):
                    response = client.get(endpoint)
                    self.assertEqual(response.status_code, 200)
                    self.assertIn("站务工作台", response.get_data(as_text=True))

    def test_rail_web_flow(self):
        passenger, clerk = app.test_client(), app.test_client()
        passenger.post("/", data=dict(kind="passenger", card="450102199001010001", phone="13810000001"))
        clerk.post("/", data=dict(login="user02", password="123456"))
        self.assertIn("普通座", passenger.get("/booking").get_data(as_text=True))
        page = passenger.get("/booking?mode=铁路").get_data(as_text=True)
        for label in ("南宁东站", "柳州站", "硬座", "硬卧", "71.28", "126.72", "共 2 班"):
            self.assertIn(label, page)
        sid = re.search(r'name="service" value="(\d+)"', page)[1]
        data = dict(service=sid, origin=1, dest=3, kind=1, prefer="无", children=0, seat_type=4)
        result = passenger.post("/book", data=data)
        self.assertEqual(result.status_code, 302)
        self.assertIn("硬卧", passenger.get(result.location).get_data(as_text=True))
        paid = passenger.post(result.location+"/pay", data={"method": "模拟支付"}, follow_redirects=True)
        self.assertIn("126.72", paid.get_data(as_text=True))
        old_no = result.location.split("/")[-1]
        self.assertEqual(passenger.get(f"/tickets/{old_no}/qr").mimetype, "image/svg+xml")
        page = clerk.get("/service", query_string={"q": old_no}).get_data(as_text=True)
        target = re.search(r'value="(\d+-2)"', page)[1]
        action = re.search(r'action="(/service/\d+/change)"', page)[1]
        changed = clerk.post(action, data=dict(target=target), follow_redirects=True).get_data(as_text=True)
        self.assertIn("已模拟退回 ¥55.44", changed)
        action = re.search(r'action="(/service/\d+/refund)"', changed)[1]
        refunded = clerk.post(action, follow_redirects=True).get_data(as_text=True)
        self.assertIn("退票成功", refunded)
        self.assertIn("硬座", passenger.get("/orders").get_data(as_text=True))

        data["cards"] = "450102199001010001 450102199001010002"
        group = clerk.post("/group", data=data)
        order = clerk.get(group.location).get_data(as_text=True)
        self.assertGreaterEqual(order.count("硬卧"), 3)
        self.assertIn("253.44", order)
        self.assertEqual(clerk.post(group.location+"/pay", data=dict(method="现金")).status_code, 302)
        page = clerk.get("/service", query_string={"q": group.location.split("/")[-1]}).get_data(as_text=True)
        action = re.search(r'action="(/service/group/\d+/refund)"', page)[1]
        self.assertIn("团体整单退票成功", clerk.post(action, follow_redirects=True).get_data(as_text=True))
        # 硬座儿童票执行票种折扣。检票后不能重复进站或再退票。
        data.update(kind=2, seat_type=2)
        child = passenger.post("/book", data=data)
        self.assertEqual(child.status_code, 302)
        paid = passenger.post(child.location+"/pay", data=dict(method="模拟支付"), follow_redirects=True)
        self.assertIn("35.64", paid.get_data(as_text=True))
        number = child.location.split("/")[-1]
        gate = app.test_client()
        gate.post("/", data=dict(login="user47", password="123456"))
        self.assertEqual(gate.post("/checkin", data=dict(ticket=number)).status_code, 302)
        self.assertEqual(gate.post("/checkin", data=dict(ticket=number)).status_code, 409)
        with closing(db.connect()) as conn:
            tid = db.query(conn, "SELECT ticket_id FROM dbo.ticket WHERE ticket_no=?", number)[0]["ticket_id"]
            self.assertEqual(clerk.post(f"/service/{tid}/refund").status_code, 409)
            self.assertFalse(db.query(conn, "EXEC dbo.sp_CheckConsistency"))

    def test_last_berth_concurrency(self):
        with closing(db.connect()) as conn:
            sid = db.query(conn, """
                SELECT TOP 1 s.service_id FROM dbo.service s JOIN dbo.line l ON l.line_id=s.line_id
                WHERE l.line_code='TL05' ORDER BY s.depart_date,s.depart_time
            """)[0]["service_id"]
            free = db.query(conn, "EXEC dbo.sp_QueryAvailableSeats ?,1,6,N'无',4", sid)
            for i in range(len(free)-1):
                db.query(conn, """
                    DECLARE @id bigint,@no varchar(32),@tid bigint,@tn varchar(32),@fare decimal(8,2),@seat varchar(10);
                    EXEC dbo.sp_SellTicket ?,1,6,?,1,N'窗口',2,N'无',0,@id OUTPUT,@no OUTPUT,
                         @tid OUTPUT,@tn OUTPUT,@fare OUTPUT,@seat OUTPUT,4
                """, sid, i+1)
            before = db.query(conn, "SELECT COUNT(*) AS n FROM dbo.ticket_order")[0]["n"]

        ready = Barrier(2)

        def attempt(actor):
            with closing(db.connect()) as conn:
                ready.wait(timeout=10)
                try:
                    db.scoped_query(conn, "PASSENGER", actor, db.SELL, sid, 1, 6, actor, 1, "无", 0, 4)
                    return "ok"
                except pyodbc.Error as error:
                    if "50035" not in str(error):
                        raise
                    return "sold_out"

        with ThreadPoolExecutor(max_workers=2) as pool:
            self.assertCountEqual(pool.map(attempt, (60, 61)), ["ok", "sold_out"])
        with closing(db.connect()) as conn:
            self.assertFalse(db.query(conn, "EXEC dbo.sp_QueryAvailableSeats ?,1,6,N'无',4", sid))
            self.assertTrue(db.query(conn, "EXEC dbo.sp_QueryAvailableSeats ?,1,6,N'无',2", sid))
            self.assertEqual(db.query(conn, "SELECT COUNT(*) AS n FROM dbo.ticket_order")[0]["n"], before+1)
            self.assertFalse(db.query(conn, "EXEC dbo.sp_CheckConsistency"))

    def test_mixed_dispatch(self):
        from datetime import date, timedelta
        client = app.test_client()
        client.post("/", data=dict(login="user27", password="123456"))
        self.assertIn("硬座 + 硬卧", client.get("/schedule").get_data(as_text=True))
        day = date.today() + timedelta(days=10)
        data = dict(action="create", day=day.isoformat(), clock="11:30", line=36, vehicle=46, seat=0)
        self.assertEqual(client.post("/schedule", data=data).status_code, 302)
        self.assertEqual(client.post("/schedule", data=data).status_code, 409)
        with closing(db.connect()) as conn:
            result = db.query(conn, """
                SELECT seat_type_id,COUNT(*) AS n FROM dbo.service s
                JOIN dbo.service_seat ss ON s.service_id=ss.service_id
                WHERE s.line_id=36 AND s.depart_date=? GROUP BY seat_type_id ORDER BY seat_type_id
            """, day)
            self.assertEqual(result, [dict(seat_type_id=2, n=40), dict(seat_type_id=4, n=20)])


def main():
    pyodbc.pooling = False
    name = "StationTest_" + uuid.uuid4().hex
    connect = db.connect
    scripts = sorted(startup.SQL_DIR.glob("0[1-8]_*.sql"))
    with closing(connect("master")) as admin, closing(admin.cursor()) as cursor:
        cursor.execute(f"CREATE DATABASE {name}")
        try:
            batches = [(f, [sql.replace("StationTicketingDB", name) for sql in parts])
                       for f, parts in startup.script_batches(scripts)]
            startup.apply_batches(cursor, batches)
            with patch.object(db, "connect", lambda: connect(name)):
                startup.check_database()
                verify = (startup.SQL_DIR.parent / "tools" / "verify_handoff.sql").read_text("utf-8-sig")
                cursor.execute(verify.replace("StationTicketingDB", name))
                while True:
                    if cursor.description:
                        print(*(col[0] for col in cursor.description))
                        for row in cursor.fetchall():
                            print(*row)
                    if not cursor.nextset():
                        break
                for _ in range(2):
                    db.rows("EXEC dbo.sp_FillDemoServices")
                counts = db.query(admin, """
                    SELECT (SELECT COUNT(*) FROM dbo.service) AS trips,
                           (SELECT COUNT(*) FROM dbo.service_seat) AS seats,
                           (SELECT COUNT(*) FROM dbo.ticket) AS tickets,
                           (SELECT COUNT(*) FROM dbo.station) AS stations
                """)
                if counts != [dict(trips=130, seats=6620, tickets=1040, stations=72)]:
                    raise AssertionError(counts)
                suite = unittest.defaultTestLoader.loadTestsFromName("verify_sql")
                suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(WebTests))
                if not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful():
                    raise SystemExit(1)
        finally:
            cursor.execute("USE master")
            cursor.execute(f"DROP DATABASE {name}")


if __name__ == "__main__":
    main()
