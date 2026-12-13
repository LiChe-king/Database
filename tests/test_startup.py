"""不连接真实数据库，不打开网络端口。"""
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import pyodbc

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import config
import db
import startup
from app import app


class DeploymentTests(unittest.TestCase):
    def setUp(self):
        config.local_server.cache_clear()
        self.addCleanup(config.local_server.cache_clear)
        self.enterContext(patch.dict(os.environ, STATION_SERVER="", STATION_PORT="5000"))

    def test_local_instances(self):
        for name, expected in [("MSSQLSERVER", "."), ("SQLEXPRESS", r".\SQLEXPRESS")]:
            with self.subTest(name=name), patch.object(config, "installed_instances", return_value=[name]):
                config.local_server.cache_clear()
                self.assertIn(f"SERVER=lpc:{expected};", config.connection_string("master"))

    def test_multiple_instances_require_choice(self):
        with patch.object(config, "installed_instances", return_value=["MSSQLSERVER", "SQLEXPRESS"]):
            with self.assertRaisesRegex(RuntimeError, "多个"):
                config.local_server()
            os.environ["STATION_SERVER"] = r"localhost\SQLEXPRESS"
            self.assertEqual(config.local_server(), r".\SQLEXPRESS")

    def test_no_remote_database(self):
        for server in [r"other\SQL", "10.0.0.2", r".\SQL;SERVER=other"]:
            with self.subTest(server=server), self.assertRaises(RuntimeError):
                os.environ["STATION_SERVER"] = server
                config.local_server()

    @patch("builtins.print")
    @patch.object(db, "connect")
    def test_create_and_load_new_database(self, connect, _print):
        cursor = connect.return_value.cursor.return_value
        cursor.nextset.return_value = False
        startup.initialize()
        connect.assert_called_once_with("master")
        sql = [call.args[0] for call in cursor.execute.call_args_list]
        self.assertEqual(sql[0], "CREATE DATABASE StationTicketingDB")
        self.assertNotRegex("\n".join(sql), r"(?im)^\s*GO\s*$")
        self.assertLess(next(i for i, s in enumerate(sql) if "DELETE FROM dbo.oplog" in s),
                        next(i for i, s in enumerate(sql) if "PROCEDURE dbo.sp_LoginStaff" in s))

    @patch("builtins.print")
    @patch.object(db, "connect")
    def test_upgrade_preserves_data_and_rolls_back_errors(self, connect, _print):
        conn = connect.return_value
        cursor = conn.cursor.return_value
        cursor.nextset.return_value = False
        startup.upgrade()
        sql = "\n".join(call.args[0] for call in cursor.execute.call_args_list)
        self.assertNotIn("CREATE DATABASE", sql)
        self.assertNotIn("DELETE FROM dbo.oplog", sql)
        self.assertIn("fn_ClassAvailability", sql)
        self.assertIn("EXEC dbo.sp_PrepareDemoRail", sql)
        self.assertIn("EXEC dbo.sp_FillDemoServices", sql)
        self.assertIn("UX_ticket_original", sql)
        self.assertIn("db_ticket_gate", sql)
        self.assertIn("sp_BookForSession", sql)
        conn.commit.assert_called_once()
        cursor.execute.side_effect = pyodbc.Error("update failed")
        with self.assertRaises(RuntimeError):
            startup.upgrade()
        conn.rollback.assert_called_once()
        conn.commit.assert_called_once()

    @patch.object(db, "connect")
    def test_existing_database_never_seeded(self, connect):
        cursor = connect.return_value.cursor.return_value
        cursor.execute.side_effect = pyodbc.Error("database already exists (1801)")
        with self.assertRaisesRegex(RuntimeError, "已存在"):
            startup.initialize()
        cursor.execute.assert_called_once_with("CREATE DATABASE StationTicketingDB")

    @patch("builtins.print")
    @patch.object(db, "connect")
    def test_failed_batch_stops_initialization(self, connect, _print):
        cursor = connect.return_value.cursor.return_value
        cursor.nextset.side_effect = pyodbc.Error("batch failed")
        with self.assertRaisesRegex(RuntimeError, "01_schema.sql 第 1 批"):
            startup.initialize()
        self.assertEqual(cursor.execute.call_count, 2)

    @patch.object(db, "connect")
    @patch.object(db, "query", return_value=[{"staff": 1, "reschedule": None}])
    def test_incomplete_database(self, query, connect):
        with self.assertRaisesRegex(RuntimeError, "缺少售票接口"):
            startup.check_database()

    @patch.object(startup, "create_server")
    @patch.object(startup, "BackgroundScheduler")
    @patch("builtins.print")
    @patch.object(db, "rows")
    def test_one_web_server_one_scheduler(self, rows, _print, scheduler, create_server):
        ips = ["127.0.0.1", "192.168.1.20", "192.168.1.20", "203.0.113.1"]
        with patch("socket.gethostbyname_ex", return_value=("host", [], ips)):
            startup.serve(app)
        create_server.assert_called_once_with(app, listen="127.0.0.1:5000 192.168.1.20:5000")
        create_server.return_value.run.assert_called_once()
        self.assertEqual([item.args[0] for item in rows.call_args_list],
                         ["EXEC dbo.sp_RefreshServices", "EXEC dbo.sp_FillDemoServices"])
        scheduler.return_value.add_job.assert_any_call(
            db.rows, "interval", seconds=30, args=["EXEC dbo.sp_RefreshServices"])
        scheduler.return_value.add_job.assert_any_call(
            db.rows, "cron", hour=0, minute=0, args=["EXEC dbo.sp_FillDemoServices"],
            misfire_grace_time=None)
        scheduler.return_value.shutdown.assert_called_once()

    @patch.object(startup, "create_server")
    @patch.object(startup, "BackgroundScheduler")
    @patch("builtins.print")
    @patch.object(db, "rows")
    def test_local_only(self, rows, _print, scheduler, create_server):
        with patch.object(startup, "lan_addresses") as addresses:
            startup.serve(app, local_only=True)
        addresses.assert_not_called()
        create_server.assert_called_once_with(app, listen="127.0.0.1:5000")

    @patch.object(db, "rows")
    def test_lan_browser_sessions(self, rows):
        origin = "http://192.168.1.20:5000"
        first, second = app.test_client(), app.test_client()
        page = first.get("/", base_url=origin)
        self.assertIn(b'href="/static/station.css"', page.data)
        rows.return_value = [{"passenger_id": 1, "passenger_name": "测试"}]
        result = first.post("/", base_url=origin,
                            data={"kind": "passenger", "card": "1", "phone": "2"})
        self.assertEqual(result.location, "/booking")
        rows.return_value = []
        self.assertEqual(first.get("/orders", base_url=origin).status_code, 200)
        self.assertEqual(second.get("/orders", base_url=origin).location, "/")
